#!/bin/bash
# Self-heal frpc containers based on live proxy status rather than a single log pattern.
#
# Policy:
# - Probe `frpc status` every CHECK_INTERVAL seconds and compare against proxies in frpc.toml.
# - Healthy: valid `Proxy Status...` header and every expected proxy is `running`.
# - Unhealthy: zero active proxies (disconnected/reconnecting), missing/non-running proxy,
#   or admin API unreachable/timeout after STARTUP_GRACE seconds.
# - Require FAIL_THRESHOLD consecutive unhealthy checks before `docker kill`, then apply
#   exponential backoff cooldown (COOLDOWN_STEPS) until the container recovers.

SERVICE_NAMES="${SERVICE_NAMES:-frpc_ningbo}"
CHECK_INTERVAL="${CHECK_INTERVAL:-60}"
STARTUP_GRACE="${STARTUP_GRACE:-180}"
FAIL_THRESHOLD="${FAIL_THRESHOLD:-3}"
COOLDOWN_STEPS="${COOLDOWN_STEPS:-120 300 900 1800}"
API_TIMEOUT="${API_TIMEOUT:-5s}"
EXEC_TIMEOUT="${EXEC_TIMEOUT:-10s}"
LOG_TAIL_LINES="${LOG_TAIL_LINES:-20}"
FRPC_CONFIG_PATH="${FRPC_CONFIG_PATH:-/etc/frp/frpc.toml}"

declare -A FAIL_STREAK=()
declare -A KILL_STREAK=()
declare -A COOLDOWN_UNTIL=()
declare -A LAST_CONTAINER=()

now_epoch() {
    date -u +%s
}

log() {
    echo "$(date -Iseconds) $1"
}

container_uptime_seconds() {
    local container_id="$1"
    local now="$2"
    local started_at started_epoch uptime

    started_at=$(docker inspect --format '{{.State.StartedAt}}' "$container_id" 2>/dev/null) || return 1
    if [ -z "$started_at" ] || [[ "$started_at" == 0001-01-01* ]]; then
        return 1
    fi
    started_epoch=$(date -u -d "$started_at" +%s 2>/dev/null) || return 1
    uptime=$(( now - started_epoch ))
    if [ "$uptime" -lt 0 ]; then
        uptime=0
    fi
    echo "$uptime"
}

expected_proxies_from_toml() {
    awk '
        {
            gsub(/\r/, "")
            sub(/#.*$/, "")
            gsub(/^[ \t]+|[ \t]+$/, "")
        }
        /^\[\[proxies\]\]$/ { in_proxy = 1; next }
        /^\[/ { in_proxy = 0; next }
        in_proxy && /^name[ \t]*=/ {
            val = $0
            sub(/^name[ \t]*=[ \t]*/, "", val)
            gsub(/^["'\'']|["'\'']$/, "", val)
            if (val != "") print val
        }
    '
}

# Evaluate `frpc status` output against an optional space-separated list of expected proxy names.
# Exit codes:
#   0 = healthy (all expected proxies are running)
#   1 = unhealthy: zero active proxies (disconnected / reconnecting)
#   2 = unhealthy: one or more proxies are non-running or missing
#   3 = unrecognized output format (missing `Proxy Status...` header)
evaluate_proxy_status() {
    local expected="$1"
    awk -v expected="$expected" '
        BEGIN {
            n_exp = split(expected, exp_arr, /[ \t\n]+/)
            exp_count = 0
            for (i = 1; i <= n_exp; i++) {
                if (exp_arr[i] != "" && !(exp_arr[i] in exp_map)) {
                    exp_map[exp_arr[i]] = 1
                    exp_order[++exp_count] = exp_arr[i]
                }
            }
        }
        {
            gsub(/\r/, "")
            gsub(/\033\[[0-9;]*m/, "")
        }
        /^Proxy Status\.\.\./ {
            seen_header = 1
            next
        }
        NF == 0 {
            table = 0
            next
        }
        $1 == "Name" && $2 == "Status" {
            table = 1
            next
        }
        table && NF >= 2 {
            proxies++
            name = $1
            st = $2
            if ($2 == "start" && $3 == "error") {
                st = "start error"
            }
            seen[name] = st
            if (st == "running") {
                running++
            } else {
                unhealthy++
                bad = (bad ? bad ", " : "") name "=" st
            }
        }
        END {
            if (!seen_header) {
                print "unrecognized status output (missing header)"
                exit 3
            }
            if (proxies == 0) {
                print "0 active proxies (disconnected/reconnecting)"
                exit 1
            }
            missing = ""
            for (i = 1; i <= exp_count; i++) {
                name = exp_order[i]
                if (!(name in seen)) {
                    missing = (missing ? missing ", " : "") name
                }
            }
            if (unhealthy > 0 || missing != "") {
                msg = sprintf("%d/%d running", running + 0, proxies)
                if (bad != "") msg = msg "; unhealthy: " bad
                if (missing != "") msg = msg "; missing: " missing
                print msg
                exit 2
            }
            if (exp_count > 0) {
                printf "all %d expected proxies running (%d total)\n", exp_count, proxies
            } else {
                printf "all %d proxies running\n", proxies
            }
            exit 0
        }
    '
}

cooldown_for_streak() {
    local streak="$1"
    local steps count idx
    read -r -a steps <<< "$COOLDOWN_STEPS"
    count="${#steps[@]}"
    if [ "$count" -eq 0 ]; then
        echo 120
        return
    fi
    idx=$(( streak - 1 ))
    if [ "$idx" -lt 0 ]; then
        idx=0
    elif [ "$idx" -ge "$count" ]; then
        idx=$(( count - 1 ))
    fi
    echo "${steps[$idx]}"
}

query_expected_proxies() {
    local container_id="$1"
    timeout "$EXEC_TIMEOUT" docker exec "$container_id" cat "$FRPC_CONFIG_PATH" 2>/dev/null \
        | expected_proxies_from_toml \
        | tr '\n' ' '
}

query_frpc_status() {
    local container_id="$1"
    # Query the local admin API directly, even when the client container has outbound proxy variables.
    timeout "$EXEC_TIMEOUT" docker exec -e "NO_PROXY=*" -e "no_proxy=*" "$container_id" \
        frpc status -c "$FRPC_CONFIG_PATH" --api-timeout "$API_TIMEOUT" 2>&1
}

check_service() {
    local svc="$1"
    local container_id now uptime expected_proxies
    local status_output status_rc eval_summary eval_rc
    local reason err_line first_line fail_streak cooldown_until remaining
    local recheck_output recheck_rc recheck_summary recheck_eval_rc
    local logs kill_streak cooldown

    log "[$svc] checking..."

    container_id=$(docker ps --filter "name=${svc}" --format "{{.ID}}" 2>/dev/null | sed -n '1p')
    if [ -z "$container_id" ]; then
        log "[$svc] WARN: no running container, skip"
        return 0
    fi
    log "[$svc] container: $container_id"

    if [ "${LAST_CONTAINER[$svc]:-}" != "$container_id" ]; then
        if [ -n "${LAST_CONTAINER[$svc]:-}" ]; then
            log "[$svc] container changed: ${LAST_CONTAINER[$svc]} -> $container_id (resetting fail streak)"
        fi
        LAST_CONTAINER[$svc]="$container_id"
        FAIL_STREAK[$svc]=0
    fi

    now=$(now_epoch)
    if ! uptime=$(container_uptime_seconds "$container_id" "$now"); then
        log "[$svc] WARN: cannot inspect container start time, skip"
        return 0
    fi

    expected_proxies=$(query_expected_proxies "$container_id")
    status_output=$(query_frpc_status "$container_id")
    status_rc=$?

    reason=""
    if [ "$status_rc" -ne 0 ]; then
        err_line=$(printf '%s\n' "$status_output" | sed -n '1p')
        if [ "$uptime" -lt "$STARTUP_GRACE" ]; then
            log "[$svc] INFO: container starting (uptime ${uptime}s < ${STARTUP_GRACE}s), status unavailable: ${err_line:-rc=$status_rc}"
            FAIL_STREAK[$svc]=0
            return 0
        fi
        reason="frpc status failed (rc=$status_rc): ${err_line:-no output}"
    else
        eval_summary=$(printf '%s\n' "$status_output" | evaluate_proxy_status "$expected_proxies")
        eval_rc=$?
        if [ "$eval_rc" -eq 0 ]; then
            if [ "${FAIL_STREAK[$svc]:-0}" -gt 0 ] || [ "${KILL_STREAK[$svc]:-0}" -gt 0 ]; then
                log "[$svc] RECOVERED: $eval_summary (resetting streaks)"
            else
                log "[$svc] OK: $eval_summary"
            fi
            FAIL_STREAK[$svc]=0
            KILL_STREAK[$svc]=0
            COOLDOWN_UNTIL[$svc]=0
            return 0
        elif [ "$eval_rc" -eq 3 ]; then
            first_line=$(printf '%s\n' "$status_output" | sed -n '1p')
            log "[$svc] WARN: $eval_summary (first line: ${first_line:-<empty>}), no action"
            return 0
        else
            if [ "$uptime" -lt "$STARTUP_GRACE" ]; then
                log "[$svc] INFO: container starting (uptime ${uptime}s < ${STARTUP_GRACE}s), waiting ($eval_summary)"
                FAIL_STREAK[$svc]=0
                return 0
            fi
            reason="$eval_summary"
        fi
    fi

    fail_streak=$(( ${FAIL_STREAK[$svc]:-0} + 1 ))
    FAIL_STREAK[$svc]="$fail_streak"
    log "[$svc] UNHEALTHY ($fail_streak / $FAIL_THRESHOLD): $reason"

    if [ "$fail_streak" -lt "$FAIL_THRESHOLD" ]; then
        return 0
    fi

    cooldown_until="${COOLDOWN_UNTIL[$svc]:-0}"
    if [ "$now" -lt "$cooldown_until" ]; then
        remaining=$(( cooldown_until - now ))
        log "[$svc] COOLDOWN: ${remaining}s remaining before next restart (kill streak #${KILL_STREAK[$svc]:-0}), skipping kill"
        return 0
    fi

    # Final re-check right before killing in case the client recovered during this tick.
    recheck_output=$(query_frpc_status "$container_id")
    recheck_rc=$?
    if [ "$recheck_rc" -eq 0 ]; then
        recheck_summary=$(printf '%s\n' "$recheck_output" | evaluate_proxy_status "$expected_proxies")
        recheck_eval_rc=$?
        if [ "$recheck_eval_rc" -eq 0 ]; then
            log "[$svc] RECOVERED on pre-kill recheck: $recheck_summary (resetting streaks)"
            FAIL_STREAK[$svc]=0
            KILL_STREAK[$svc]=0
            COOLDOWN_UNTIL[$svc]=0
            return 0
        elif [ "$recheck_eval_rc" -eq 3 ]; then
            log "[$svc] WARN: pre-kill recheck returned unrecognized status, aborting kill"
            return 0
        fi
    fi

    log "[$svc] ALERT: unhealthy for $fail_streak consecutive checks ($reason), killing $container_id"
    if [ -n "$status_output" ]; then
        log "[$svc] last frpc status output:"
        echo "----------------------------------------"
        echo "$status_output"
        echo "----------------------------------------"
    fi
    if logs=$(docker logs --tail "$LOG_TAIL_LINES" "$container_id" 2>&1); then
        log "[$svc] recent log tail from $container_id:"
        echo "----------------------------------------"
        echo "$logs"
        echo "----------------------------------------"
    fi

    if ! docker kill "$container_id"; then
        log "[$svc] WARN: docker kill failed for $container_id"
        return 0
    fi

    kill_streak=$(( ${KILL_STREAK[$svc]:-0} + 1 ))
    cooldown=$(cooldown_for_streak "$kill_streak")
    KILL_STREAK[$svc]="$kill_streak"
    FAIL_STREAK[$svc]=0
    COOLDOWN_UNTIL[$svc]=$(( now + cooldown ))
    log "[$svc] docker kill sent to $container_id (kill streak #$kill_streak, next cooldown ${cooldown}s); Swarm will reschedule"
}

main() {
    if [ -z "$SERVICE_NAMES" ]; then
        log "FATAL: No SERVICE_NAMES provided."
        exit 1
    fi

    log "============================================"
    log "frp-monitor started"
    log "  watching services: $SERVICE_NAMES"
    log "  check interval   : ${CHECK_INTERVAL}s"
    log "  startup grace    : ${STARTUP_GRACE}s"
    log "  fail threshold   : $FAIL_THRESHOLD"
    log "  cooldown steps   : $COOLDOWN_STEPS"
    log "  action on alert  : docker kill <container>"
    log "============================================"

    local tick=0
    local svc
    while true; do
        sleep "$CHECK_INTERVAL"
        tick=$((tick + 1))

        log "--- tick #$tick ---"

        for svc in $SERVICE_NAMES; do
            check_service "$svc"
        done
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
