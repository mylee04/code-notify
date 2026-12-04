#!/bin/bash

# Verifies Oh My Pi (omp) support:
#   - detection from PATH / config dir
#   - `enable` writes a valid managed extension module forwarding raw events
#   - the generated extension's runtime contract (notifier.sh omp <event> [detail])
#   - notifier mapping for completion, error, approval, and subagent events
#   - event switches (stop/error/approval/subagent): defaults, add/remove, reset
#   - notifier and extension both honor the event switches
#   - `disable` removes only the managed file, preserving user-owned ones
#   - global kill switch suppresses omp notifications
#   - `enable` refuses to overwrite a non-managed extension file
#   - `detect_omp` does not stay true after enable+disable with no binary

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$SCRIPT_DIR/../lib/code-notify"
NOTIFIER="$LIB_DIR/core/notifier.sh"

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; exit 1; }

test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

export HOME="$test_dir/home"
fake_bin="$test_dir/bin"
log_dir="$test_dir/log"
mkdir -p "$HOME/.claude/notifications" "$HOME/.claude/logs" "$fake_bin" "$log_dir"

# Fake desktop notifier so the runtime contract can be asserted headlessly.
case "$(uname -s)" in
    Darwin)
        notification_log="$log_dir/terminal-notifier.log"
        cat > "$fake_bin/terminal-notifier" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$notification_log"
EOF
        ;;
    Linux)
        notification_log="$log_dir/notify-send.log"
        cat > "$fake_bin/notify-send" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$notification_log"
EOF
        ;;
    *)
        echo "SKIP: unsupported OS for omp extension test"
        exit 0
        ;;
esac

# Fake omp binary so detection reports omp as installed.
cat > "$fake_bin/omp" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$fake_bin"/*

# Source the library under the temp HOME so omp paths resolve into the sandbox.
source "$LIB_DIR/utils/detect.sh"
source "$LIB_DIR/core/config.sh"

ext_file="$HOME/.omp/agent/extensions/code-notify.js"

# 1. Detection picks up omp when the command is present.
PATH="$fake_bin:$PATH" is_tool_installed "omp" || fail "omp not detected when the 'omp' binary is present"
case " $(PATH="$fake_bin:$PATH" get_installed_tools) " in
    *" omp "*) ;;
    *) fail "get_installed_tools did not include omp" ;;
esac
pass "omp detected from PATH"

# 2. Enable writes a valid managed extension module.
enable_omp_hooks || fail "enable_omp_hooks failed"
[[ -f "$ext_file" ]] || fail "extension file not created at $ext_file"
grep -q "$OMP_EXTENSION_MARKER" "$ext_file" || fail "managed marker missing from extension"
grep -q 'pi.on("agent_end"' "$ext_file" || fail "extension does not hook agent_end"
grep -q 'pi.on("tool_approval_requested"' "$ext_file" || fail "extension does not hook tool approvals"
grep -q 'pi.on("session_stop"' "$ext_file" || fail "extension does not wait for session settle"
grep -q 'interrupted by user' "$ext_file" || fail "extension does not separate operator cancels"
grep -q 'pi.on("tool_call"' "$ext_file" || fail "extension does not hook omp questions"
# Extension forwards raw events; notifier owns the success/error mapping.
grep -q '"omp", "agent_end"' "$ext_file" || fail "extension does not forward agent_end events"
grep -q '"omp", "approval"' "$ext_file" || fail "extension does not forward approval events"
grep -q '"omp", "subagent_end"' "$ext_file" || fail "extension does not forward subagent events"
grep -q 'import { readFileSync }' "$ext_file" || fail "extension does not read the event config"
grep -q 'enabledEvents' "$ext_file" || fail "extension does not implement event switches"
grep -q "$NOTIFIER" "$ext_file" || fail "extension does not embed the resolved notifier path"
is_omp_enabled || fail "is_omp_enabled returned false after enable"

# 2b. A managed file without the v2 marker is stale: upgrading `cn on omp` must
#     regenerate it instead of reporting "already enabled".
printf '%s\n' "// $OMP_EXTENSION_MARKER" "// legacy extension" > "$ext_file"
is_omp_enabled && fail "legacy managed extension must not count as enabled"
enable_omp_hooks || fail "enable_omp_hooks failed to regenerate a stale extension"
grep -q "$OMP_EXTENSION_VERSION_MARKER" "$ext_file" || fail "regenerated extension is missing the v2 marker"
is_omp_enabled || fail "is_omp_enabled returned false after regeneration"
pass "stale managed extension is regenerated"

# 2c. Event switches: defaults, add/remove, and reset.
[[ "$(get_omp_events)" == "stop|error|approval" ]] || fail "unexpected default omp events: $(get_omp_events)"
omp_event_is_enabled "subagent" && fail "subagent must be off by default"
disable_omp_event "approval"
[[ "$(get_omp_events)" == "stop|error" ]] || fail "disable_omp_event did not remove approval"
omp_event_is_enabled "approval" && fail "approval still enabled after disable"
enable_omp_event "approval"
[[ "$(get_omp_events)" == "stop|error|approval" ]] || fail "enable_omp_event did not restore approval"
set_omp_events "bogus|subagent|approval"
[[ "$(get_omp_events)" == "approval|subagent" ]] || fail "event normalization did not filter/reorder: $(get_omp_events)"
reset_omp_events
[[ ! -f "$OMP_EVENTS_FILE" ]] || fail "reset_omp_events left the config file behind"
[[ "$(get_omp_events)" == "stop|error|approval" ]] || fail "defaults not restored after reset"
pass "omp event switches default, add, remove, normalize, and reset"

# JS validity check: copy to .mjs so Node parses it as ESM regardless of version.
if command -v node >/dev/null 2>&1; then
    cp "$ext_file" "$test_dir/code-notify-check.mjs"
    node --check "$test_dir/code-notify-check.mjs" || fail "generated extension is not valid JavaScript"
fi

# Functional import harness: load the extension under a fake pi API and verify
# that the agent_end handler calls exec with the right arguments.
if command -v node >/dev/null 2>&1; then
    node "$SCRIPT_DIR/omp-extension-harness.mjs" "$test_dir/code-notify-check.mjs" bash || fail "functional JS harness failed"
    pass "functional JS harness: all runtime contract cases pass"
fi

# 3. Runtime contract: the extension forwards raw events; the notifier maps them.
# The project name comes from $PWD, so run each case in a predictable directory.
# Assert on the notifier's own log so the same checks work on macOS, Linux, and WSL.
notifier_log="$HOME/.claude/logs/notifications.log"

run_notifier() {
    (
        cd "$test_dir"
        mkdir -p demo && cd demo
        PATH="$fake_bin:/usr/bin:/bin:/usr/sbin:/sbin" \
            CODE_NOTIFY_STOP_RATE_LIMIT_SECONDS=0 \
            CODE_NOTIFY_NOTIFICATION_RATE_LIMIT_SECONDS=0 \
            CODE_NOTIFY_EVENT_RATE_LIMIT_SECONDS=0 \
            bash "$NOTIFIER" "$@" </dev/null
    )
}

> "$notifier_log"
run_notifier omp agent_end stop
grep -q "\[omp\] \[demo\] omp completed the task" "$notifier_log" || fail "omp agent_end did not produce a completion notification for the project"
pass "notifier renders omp agent_end as a completion notification"

> "$notifier_log"
run_notifier omp agent_end error
grep -q "\[omp\] \[demo\] An error occurred in omp" "$notifier_log" || fail "omp agent_end error did not produce an error notification"
pass "notifier maps the error stop reason"

> "$notifier_log"
run_notifier omp agent_end aborted
grep -q "\[omp\] \[demo\] omp session cancelled" "$notifier_log" || fail "omp aborted did not produce a cancelled notification"
grep -q "Error" "$notifier_log" && fail "omp aborted was still treated as an error"
pass "notifier maps aborted to a cancelled notification"

> "$notifier_log"
run_notifier omp approval
grep -q "\[omp\] \[demo\] omp needs your input" "$notifier_log" || fail "omp approval did not produce an input-required notification"
pass "notifier maps omp approvals"

> "$notifier_log"
set_omp_events "stop|error|approval|subagent"
run_notifier omp subagent_end
grep -q "\[omp\] \[demo\] omp subagent completed" "$notifier_log" || fail "omp subagent_end did not produce a subagent notification"
pass "notifier maps omp subagent completions"
reset_omp_events

# 3b. Kill-switch suppresses omp notifications (P1 regression test).
# The stop reason is arg3, so this also guards the project-scope exclusion.
> "$notifier_log"
touch "$HOME/.claude/notifications/disabled"
run_notifier omp agent_end stop
[[ ! -s "$notifier_log" ]] || fail "kill switch did not suppress omp notification"
rm -f "$HOME/.claude/notifications/disabled"
pass "global kill switch suppresses omp notifications"

# 3c. Mute also covers error outcomes, so `cn off omp` silences a failed run.
> "$notifier_log"
touch "$HOME/.claude/notifications/disabled.omp"
run_notifier omp agent_end error
[[ ! -s "$notifier_log" ]] || fail "tool mute did not suppress omp error notification"
rm -f "$HOME/.claude/notifications/disabled.omp"
pass "tool mute suppresses omp error notifications"

# 3d. Legacy contract stays valid for extensions generated before the v2 marker.
> "$notifier_log"
run_notifier stop omp
grep -q "\[omp\] \[demo\] omp completed the task" "$notifier_log" || fail "legacy 'stop omp' no longer renders a completion notification"

> "$notifier_log"
run_notifier error omp
grep -q "\[omp\] \[demo\] An error occurred in omp" "$notifier_log" || fail "legacy 'error omp' no longer renders an error notification"
pass "legacy stop/error omp invocations still work"

# 3e. Event switches also filter direct/legacy notifier calls, not just the extension.
set_omp_events "error"
> "$notifier_log"
run_notifier omp agent_end stop
[[ ! -s "$notifier_log" ]] || fail "disabled stop still produced a notification"

> "$notifier_log"
run_notifier stop omp
[[ ! -s "$notifier_log" ]] || fail "legacy stop ignored the omp event switch"

> "$notifier_log"
run_notifier omp agent_end error
grep -q "\[omp\] \[demo\] An error occurred in omp" "$notifier_log" || fail "enabled error did not notify while other events were off"
reset_omp_events
pass "notifier honors omp event switches for direct and legacy calls"

# 4. Disable removes the managed file.
enable_omp_hooks || fail "enable_omp_hooks failed"
disable_omp_hooks || fail "disable_omp_hooks failed"
[[ ! -f "$ext_file" ]] || fail "managed extension not removed on disable"
is_omp_enabled && fail "is_omp_enabled returned true after disable"
pass "disable removes the managed extension"

# 5. Disable preserves a user-owned file at the same path.
mkdir -p "$(dirname "$ext_file")"
printf '%s\n' "// my own omp extension" > "$ext_file"
disable_omp_hooks || fail "disable_omp_hooks failed on a user-owned file"
[[ -f "$ext_file" ]] || fail "disable clobbered a non-managed extension file"
pass "disable preserves a non-managed extension file"

# 6. Enable refuses to overwrite a non-managed extension file (P2 clobber fix).
rm -f "$ext_file"
mkdir -p "$(dirname "$ext_file")"
printf '%s\n' "// user's own extension -- do not clobber" > "$ext_file"
enable_omp_hooks 2>/dev/null && fail "enable_omp_hooks should have refused to overwrite non-managed file"
[[ "$(head -n 1 "$ext_file")" == "// user's own extension -- do not clobber" ]] || \
    fail "enable_omp_hooks clobbered a non-managed extension file"
# Clean up for detection test
rm -f "$ext_file"
pass "enable refuses to overwrite a non-managed extension file"

# 7. Detection is binary-only (matches detect_codex / detect_gemini_cli). Leftover
#    ~/.omp dirs -- from a prior `cn on omp`, or from omp's own data that survives a
#    binary uninstall -- must NOT make detect_omp report omp as installed.
(
    sticky_home="$(mktemp -d)/home"
    export HOME="$sticky_home"
    mkdir -p "$sticky_home"
    export OMP_HOME="$sticky_home/.omp"
    # config.sh was sourced at the top of this file; its OMP_* vars leak into this
    # subshell and would shadow the fresh OMP_HOME (config.sh uses ${VAR:-default}).
    # Clear them so every omp path recomputes under sticky_home.
    unset OMP_EXTENSIONS_DIR OMP_EXTENSION_FILE
    source "$LIB_DIR/utils/detect.sh"
    source "$LIB_DIR/core/config.sh"
    PATH="/usr/bin:/bin:/usr/sbin:/sbin"   # deliberately no omp binary on PATH
    # Simulate leftovers: omp's own data dir, plus a full enable+disable cycle.
    mkdir -p "$OMP_HOME/agent/sessions"
    : > "$OMP_HOME/agent/agent.db"
    enable_omp_hooks &>/dev/null || true
    disable_omp_hooks &>/dev/null || true
    if detect_omp &>/dev/null; then
        echo "FAIL: detect_omp reported omp installed with no binary (leftover ~/.omp dir fooled it)"
        exit 1
    fi
    rm -rf "$sticky_home"
)
pass "detect_omp is binary-only: leftover ~/.omp dirs do not trigger detection"

echo "All omp extension tests passed"
