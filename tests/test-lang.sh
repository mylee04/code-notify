#!/bin/bash

# Verifies the i18n feature:
#   - default language is English
#   - set_lang zh persists and t() returns Chinese
#   - unknown keys fall back to the key itself
#   - notifier.sh renders Chinese notification text
#   - switching back to English restores the original strings

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$SCRIPT_DIR/../lib/code-notify"

fail() { echo "FAIL: $1"; exit 1; }
pass() { echo "PASS: $1"; }

test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

export HOME="$test_dir/home"
fake_bin="$test_dir/bin"
mkdir -p "$HOME/.claude/notifications" "$HOME/.claude/logs" "$fake_bin"

# Fake desktop notifier so the test never shows a real notification.
case "$(uname -s)" in
    Darwin)
        cat > "$fake_bin/terminal-notifier" <<EOF
#!/bin/bash
exit 0
EOF
        ;;
    Linux)
        cat > "$fake_bin/notify-send" <<EOF
#!/bin/bash
exit 0
EOF
        ;;
    *)
        echo "SKIP: unsupported OS for i18n test"
        exit 0
        ;;
esac
chmod +x "$fake_bin"/*

source "$LIB_DIR/utils/lang.sh"

# 1. English is the default and does not need a config file.
[[ "$(get_lang)" == "en" ]] || fail "default language is not en"
[[ "$(t "task_complete")" == "Task Complete" ]] || fail "English task_complete missing"
[[ "$(t "completed_the_task")" == "completed the task" ]] || fail "English completed_the_task missing"
pass "English defaults"

# 2. Switching to Chinese persists and translates.
set_lang "zh"
[[ "$(get_lang)" == "zh" ]] || fail "get_lang did not return zh after set_lang"
[[ "$(t "task_complete")" == "任务完成" ]] || fail "Chinese task_complete missing"
[[ "$(t "completed_the_task")" == "已完成任务" ]] || fail "Chinese completed_the_task missing"
[[ "$(t "error_occurred")" == "发生了一个错误：{tool}" ]] || fail "Chinese error_occurred missing"
[[ "$(t "cancelled")" == "已取消" ]] || fail "Chinese cancelled missing"
[[ "$(t "session_cancelled")" == "会话已取消" ]] || fail "Chinese session_cancelled missing"
[[ "$(t "unknown_key")" == "unknown_key" ]] || fail "unknown key did not fall back to itself"
[[ "$(cat "$HOME/.claude/notifications/lang")" == "zh" ]] || fail "language file was not written"
pass "Chinese translations and unknown-key fallback"

# 3. notifier.sh renders the localized message.
mkdir -p "$test_dir/demo"
(
    cd "$test_dir/demo"
    PATH="$fake_bin:$PATH" \
        CODE_NOTIFY_STOP_RATE_LIMIT_SECONDS=0 \
        bash "$LIB_DIR/core/notifier.sh" stop claude </dev/null
)
notifier_log="$HOME/.claude/logs/notifications.log"
grep -q "已完成任务" "$notifier_log" || fail "notifier did not render Chinese completion text"
pass "notifier renders Chinese text"

# 4. Switching back to English restores the original text.
set_lang "en"
[[ "$(get_lang)" == "en" ]] || fail "get_lang did not return en after switching back"
[[ "$(t "task_complete")" == "Task Complete" ]] || fail "English text did not come back"
pass "switching back to English"

echo "All i18n tests passed"
