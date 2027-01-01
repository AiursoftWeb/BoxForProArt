#!/bin/sh
set -eu

root=/runner-data
interval=${CHECK_INTERVAL_SECONDS:-1800}
high=${HIGH_WATERMARK_BYTES:-107374182400}
low=${LOW_WATERMARK_BYTES:-85899345920}
request=
sleep_pid=

is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

for value in "$interval" "$high" "$low"; do
    if ! is_uint "$value"; then
        echo "Cleaner settings must be nonnegative integers" >&2
        exit 1
    fi
done
if [ "$interval" -eq 0 ] || [ "$low" -ge "$high" ]; then
    echo "Cleaner interval must be positive and low watermark must be below high watermark" >&2
    exit 1
fi

cleanup_request() {
    if [ -n "$sleep_pid" ]; then
        kill "$sleep_pid" 2>/dev/null || true
    fi
    if [ -n "$request" ]; then
        rm -f -- "$request"
    fi
}
trap cleanup_request EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# A local bind volume needs one cleaner per Swarm node. The lock also prevents
# overlapping cleaners during service replacement or a manual invocation.
exec 7>"$root/.cleaner.lock"
if ! flock -w 65 -x 7; then
    echo "Another runner cleaner still owns this node after 65s; exiting" >&2
    exit 1
fi

# Recover from an interrupted cleaner. A waiting runner can then accept jobs.
for slot in "$root"/*; do
    [ -f "$slot/.cleanup.ready" ] || continue
    rm -f -- "$slot/.cleanup.request"
done

used_bytes() {
    du_rc=0
    # Use -l (--count-links) so GNU du does not allocate a huge in-memory inode
    # hash table when scanning millions of CI build files.
    du_out=$(du -s -l -B1 -- "$root") || du_rc=$?
    du_val=${du_out%%[[:space:]]*}
    if ! is_uint "$du_val"; then
        echo "ERROR: failed to measure $root usage (du exit=$du_rc, output='$du_val')" >&2
        return 1
    fi
    if [ "$du_rc" -ne 0 ]; then
        echo "WARNING: du exited with code $du_rc while scanning $root (likely concurrent runner file changes); using reported $du_val bytes" >&2
    fi
    printf '%s\n' "$du_val"
}

while :; do
    used=
    if ! used=$(used_bytes); then
        echo "WARNING: skipping cleanup cycle because $root usage could not be measured; will retry after ${interval}s" >&2
        used=
    fi
    if [ -n "$used" ] && [ "$used" -gt "$high" ]; then
        echo "Runner data uses $used bytes (limit $high); draining one runner at a time"
        for slot in "$root"/*; do
            [ -f "$slot/.cleanup.ready" ] || continue
            [ -d "$slot/builds" ] || continue

            request="$slot/.cleanup.request"
            : > "$request"
            exec 8>"$slot/.cleanup.lock"
            flock -x 8
            echo "Drained $slot; clearing its cache and, if needed, its builds"

            for kind in cache builds; do
                if [ -d "$slot/$kind" ]; then
                    find "$slot/$kind" -xdev -mindepth 1 -delete || \
                        echo "Some entries in $slot/$kind could not be removed" >&2
                fi
                if used=$(used_bytes); then
                    echo "Runner data now uses $used bytes"
                    [ "$used" -le "$low" ] && break
                else
                    echo "WARNING: could not re-measure $root after clearing $slot/$kind; continuing cleanup" >&2
                    used=
                fi
            done

            cleanup_request
            request=
            flock -u 8
            exec 8>&-
            [ -n "$used" ] && [ "$used" -le "$low" ] && break
        done
        if [ -z "$used" ]; then
            echo "WARNING: runner cleanup finished slot pass, but final usage measurement failed" >&2
        elif [ "$used" -gt "$low" ]; then
            echo "Runner data remains above target ($used bytes); no more managed directories to clean" >&2
        fi
    fi
    sleep "$interval" &
    sleep_pid=$!
    wait "$sleep_pid"
    sleep_pid=
done
