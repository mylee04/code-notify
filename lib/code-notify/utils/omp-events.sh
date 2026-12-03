#!/bin/bash

# omp notification event switches.
# The extension and both notifiers read this file so toggles apply to running
# omp sessions without regenerating the extension.

OMP_EVENTS_FILE="${CODE_NOTIFY_OMP_EVENTS_FILE:-$HOME/.claude/notifications/events-omp}"
OMP_EVENT_TYPES="stop error approval subagent"
OMP_DEFAULT_EVENTS="stop|error|approval"

# Keep a stable order so status output and files are deterministic.
normalize_omp_events() {
    local raw="$1"
    local result="" event

    # Accept pipes, commas, or one event per line.
    raw="$(printf '%s' "$raw" | tr ' ,\n\r' '||||')"

    for event in stop error approval subagent; do
        case "|$raw|" in
            *"|$event|"*) result="${result:+$result|}$event" ;;
        esac
    done

    printf '%s\n' "$result"
}

# Absent file means defaults; a present but empty file means all events off.
get_omp_events() {
    if [[ -f "$OMP_EVENTS_FILE" ]]; then
        normalize_omp_events "$(cat "$OMP_EVENTS_FILE" 2>/dev/null)"
    else
        printf '%s\n' "$OMP_DEFAULT_EVENTS"
    fi
}

set_omp_events() {
    local normalized
    normalized="$(normalize_omp_events "$1")"
    mkdir -p "$(dirname "$OMP_EVENTS_FILE")"
    printf '%s\n' "$normalized" > "$OMP_EVENTS_FILE"
}

omp_event_is_enabled() {
    local wanted="$1"
    local events

    [[ -n "$wanted" ]] || return 1
    events="$(get_omp_events)"
    [[ -n "$events" ]] || return 1
    [[ "|$events|" == *"|$wanted|"* ]]
}

enable_omp_event() {
    local event="$1"
    local events

    events="$(get_omp_events)"
    case "|$events|" in
        *"|$event|"*) return 0 ;;
    esac
    set_omp_events "${events:+$events|}${event}"
}

disable_omp_event() {
    local event="$1"
    local events result="" item
    local -a items=()

    events="$(get_omp_events)"
    IFS='|' read -r -a items <<< "$events"
    for item in "${items[@]}"; do
        [[ -n "$item" && "$item" != "$event" ]] || continue
        result="${result:+$result|}$item"
    done
    set_omp_events "$result"
}

reset_omp_events() {
    rm -f "$OMP_EVENTS_FILE"
}