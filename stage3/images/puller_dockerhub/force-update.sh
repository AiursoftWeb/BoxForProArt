#!/bin/bash
set -Eeuo pipefail

# This fixed entry point is called by DMS. Keep the same lock as start.sh so
# scheduled and approved runs cannot overlap, including while copying an image.
image_pattern='^[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)*(:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})?$'
if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && { [ "${#1}" -gt 255 ] || [[ ! "$1" =~ $image_pattern ]]; }; }; then
    echo 'Supply one concrete whitelisted public image name with an optional tag, or omit it for all configured images.' >&2
    exit 78
fi

APP_DIR="${APP_DIR:-/app}"
SYNC_RECORDS_DIR="${SYNC_RECORDS_DIR:-/app/sync_records}"
mkdir -p "$SYNC_RECORDS_DIR"
exec 9>"${SYNC_RECORDS_DIR}/puller_dockerhub.lock"
if ! flock -n 9; then
    echo 'Docker Hub Puller is already running. No new sync was started.' >&2
    exit 75
fi

echo "Starting a Docker Hub Puller force update: ${1:-all whitelisted public images}"
if CHECK_INTERVAL_SECONDS=0 "$APP_DIR/entry.sh" "$@"; then
    echo 'Docker Hub Puller mirror sync completed. Downstream pullers and service deployments must be checked separately.'
else
    result=$?
    if [ "$result" -eq 78 ]; then
        exit 78
    fi
    echo "Docker Hub Puller finished with exit code ${result}." >&2
    exit 70
fi
