#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

# The shared stage layout is maintained against BoxForGlobal/deploy.sh.
TARGET_STAGE=0
STACK_FILTER=
# Allow an early starting stage to run infrastructure with an intentionally unmatched filter.
ALLOW_INFRA_ONLY=1

# Preserve the order of business stacks on existing installations.
SORT_STACK_NAMES=0

print_info() { printf '\033[36m[ INFO ]\033[0m %s\n' "$*"; }
print_ok() { printf '\033[32m[  OK  ]\033[0m %s\n' "$*"; }
print_warn() { printf '\033[33m[ WARN ]\033[0m %s\n' "$*"; }
print_error() { printf '\033[31m[FAILED]\033[0m %s\n' "$*" >&2; }
fail() { print_error "$@"; exit 1; }

while (( $# )); do
    case "$1" in
        --stage)
            [[ "${2:-}" =~ ^[0-4]$ ]] || fail '--stage requires an integer from 0 to 4.'
            TARGET_STAGE=$2
            shift 2
            ;;
        --filter)
            [[ -n "${2:-}" && $2 != --* ]] || fail '--filter requires a stack-name substring.'
            STACK_FILTER=$2
            shift 2
            ;;
        -h|--help)
            printf '%s\n' 'Usage: deploy.sh [--stage 0..4] [--filter <stage-4 stack name substring>]'
            exit 0
            ;;
        *) fail "Unknown option: $1" ;;
    esac
done

STAGE4_STACKS=()
if (( SORT_STACK_NAMES )); then
    stack_dirs=(stage4/stacks/*)
else
    mapfile -d '' -t stack_dirs < <(find stage4/stacks -mindepth 1 -maxdepth 1 -type d -print0)
fi
for stack_dir in "${stack_dirs[@]}"; do
    [[ -f "$stack_dir/docker-compose.yml" ]] || continue
    stack_name=${stack_dir##*/}
    if [[ "$stack_name" == *"$STACK_FILTER"* ]]; then
        STAGE4_STACKS+=("$stack_name")
    fi
done
if (( ${#STAGE4_STACKS[@]} == 0 )); then
    if [[ -z "$STACK_FILTER" ]] || (( TARGET_STAGE == 4 || ! ALLOW_INFRA_ONLY )); then
        fail "No stage-4 stack matched the filter '$STACK_FILTER'."
    fi
    print_info "No stage-4 stack matched '$STACK_FILTER'; running infrastructure and shared preparation only."
fi

DOCKER=(sudo docker)
STACK_OPTIONS=(--prune --with-registry-auth)

ENV_FILE=
if [[ -f .env.prod ]]; then
    ENV_FILE=.env.prod
elif [[ -f .env ]]; then
    ENV_FILE=.env
fi

get_env_value() {
    local key=$1 line
    [[ -n "$ENV_FILE" ]] || fail "No environment file found for $key."
    line=$(grep -m1 -E "^${key}=" "$ENV_FILE" || true)
    [[ -n "$line" && -n "${line#*=}" ]] || fail "'$key' is missing or empty in $ENV_FILE."
    printf '%s' "${line#*=}"
}

render_compose() {
    local template=$1 line key value
    if [[ -z "$ENV_FILE" ]]; then
        cat -- "$template"
        return
    fi
    # Feed sed the replacements on stdin so credentials stay out of process arguments.
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == *=* && "$line" != \#* ]] || continue
        key=${line%%=*}
        [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        value=${line#*=}
        value=${value//\\/\\\\}
        value=${value//&/\\&}
        value=${value//\//\\/}
        printf 's/{{%s}}/%s/g\n' "$key" "$value"
    done < "$ENV_FILE" | sed -f - "$template"
}

deploy_stack() {
    local template=$1 stack_name=$2 resolve=$3 compose
    shift 3
    # Render completely before Docker sees the stack. The marker preserves trailing YAML newlines.
    compose=$(render_compose "$template" "$@" && printf '.') || return 1
    print_info "Deploying stack '$stack_name'."
    printf '%s' "${compose%.}" |
        "${DOCKER[@]}" stack deploy --compose-file - --detach "${STACK_OPTIONS[@]}" --resolve-image "$resolve" "$stack_name"
}

ensure_overlay_network() {
    local name=$1
    shift
    if ! "${DOCKER[@]}" network inspect "$name" >/dev/null 2>&1; then
        print_info "Creating overlay network '$name'."
        "${DOCKER[@]}" network create --driver overlay --attachable --scope swarm "$@" "$name" >/dev/null
    fi
}

function judge() {
  if [[ 0 -eq $? ]]; then
    print_ok "$1 succeeded"
    sleep 0.2
  else
    print_error "$1 failed"
    exit 1
  fi
}

function login_to_hub() {
    local registry_host=$1
    local verification_image=$2
    local username_key=${3:-DOCKERHUB_USERNAME}
    local password_key=${4:-DOCKERHUB_PASSWORD}
    local hub_username
    local hub_password

    hub_username=$(get_env_value "$username_key")
    hub_password=$(get_env_value "$password_key")

    print_ok "Logging in to $registry_host..."
    if ! printf '%s' "$hub_password" | sudo docker login "$registry_host" --username "$hub_username" --password-stdin; then
        print_error "Failed to log in to $registry_host."
        exit 1
    fi
    unset hub_password

    print_ok "Verifying access to $registry_host/$verification_image..."
    if ! sudo docker manifest inspect "$registry_host/$verification_image" >/dev/null; then
        print_error "Registry login succeeded, but the configured account cannot read $registry_host/$verification_image."
        exit 1
    fi
}

function install_yq() {
    local download_link="https://github.com/mikefarah/yq/releases/download/v4.45.1/yq_linux_amd64"
    sudo wget -O /usr/bin/yq "$download_link"
    sudo chmod +x /usr/bin/yq
}

function ensure_docker_network() {
    local swarm
    swarm=$(sudo docker info --format '{{.Swarm.LocalNodeState}} {{.Swarm.ControlAvailable}} {{.Swarm.Nodes}}')
    [[ "$swarm" = "inactive false 0" || "$swarm" = "active true 1" ]] || { echo "Expected a new host or an independent Swarm manager." >&2; return 1; }
    sudo test ! -f /var/lib/box-docker-network/pending.json || { echo "Finish the pending network migration before deploying." >&2; return 1; }
    sudo jq -e '."userland-proxy" == false' /etc/docker/daemon.json >/dev/null || { echo "Configure userland-proxy=false before initializing the gateway." >&2; return 1; }
    if sudo docker network inspect docker_gwbridge >/dev/null 2>&1; then
        [ "$(sudo docker network inspect --format '{{.Driver}} {{.EnableIPv6}} {{index .Options "com.docker.network.bridge.name"}}' docker_gwbridge)" = "bridge true docker_gwbridge" ] || { echo "Existing Docker gateway is not dual-stack; migrate it before deploying." >&2; return 1; }
    else
        [ "$swarm" = "inactive false 0" ] || { echo "Active Swarm has no gateway; repair it before deploying." >&2; return 1; }
        sudo docker network create --driver bridge --ipv6 --opt com.docker.network.bridge.name=docker_gwbridge --opt com.docker.network.bridge.enable_icc=false --opt com.docker.network.bridge.enable_ip_masquerade=true docker_gwbridge
    fi
    if [ "$swarm" = "inactive false 0" ]; then
        sudo docker swarm init --advertise-addr "$(hostname -I | awk '{print $1}')"
    fi
}

function ensure_packages_needed_ready() {
    sudo DEBIAN_FRONTEND=noninteractive apt install -y wsdd valgrind curl wget jq apt-transport-https ca-certificates docker-compose-v2 docker.io qemu-user-binfmt docker-buildx

    # Install yq. (Run install_yq only if the /usr/bin/yq does not exist.)
    [ -f /usr/bin/yq ] || install_yq

    # Add user to docker group
    sudo usermod -aG docker $USER
}

function ensure_nvidia_gpu() {
    # ensure /usr/bin/nvidia-smi exists
    if [ ! -f /usr/bin/nvidia-smi ]; then
        local doc_link=https://docs.anduinos.com/Applications/Development/Docker/Docker.html
        print_error "Please install Nvidia driver. See $doc_link for more information."
        exit 1
    fi

    ulimit -n 65535
    valgrind /usr/bin/nvidia-smi -L 2> /dev/null | grep "GPU 0" >/dev/null || {
        local doc_link=https://docs.anduinos.com/Applications/Development/Docker/Docker.html
        print_error "Please ensure you have Nvidia GPU. See $doc_link for more information."
        exit 1
    }

    # Query the package state directly; do not parse apt's human-readable listing.
    local toolkit_status
    if ! toolkit_status=$(dpkg-query -W -f='${db:Status-Status}' nvidia-container-toolkit 2>/dev/null) ||
        [ "$toolkit_status" != "installed" ]; then
        local doc_link=https://docs.anduinos.com/Applications/Development/Docker/Docker.html
        print_error "Please install nvidia-container-toolkit. See $doc_link for more information."
        exit 1
    fi
}

better_performance() {
    # Avoid system sleep (If gsettings command exists)
    if command -v gsettings &>/dev/null; then
        print_warn "Disabling sleep via gsettings..."
        gsettings set org.gnome.desktop.session idle-delay 0 || true
        gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing' || true
        gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-battery-type 'nothing' || true
    fi

    sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target

    print_ok "Applying runtime sysctl tweaks for performance..."
    sudo sysctl -w net.core.rmem_max=2500000
    sudo sysctl -w net.core.wmem_max=2500000
    sudo sysctl -w net.ipv4.tcp_congestion_control=bbr
    sudo sysctl -w net.core.default_qdisc=fq
    sudo sysctl -w fs.inotify.max_user_instances=524288
    sudo sysctl -w fs.inotify.max_user_watches=524288
    sudo sysctl -w fs.inotify.max_queued_events=524288
    sudo sysctl -w fs.aio-max-nr=2097152

    print_ok "Setting system timezone to UTC..."
    sudo timedatectl set-timezone UTC

}

function setup_docker_auto_clean() {
    echo "Configuring watermark-driven Docker cleanup every 30 minutes (with daily prune)..."
    local temp_dir
    local unit
    local changed=0
    temp_dir=$(mktemp -d)

    cat > "$temp_dir/docker-disk-monitor.sh" <<'DISKMON_EOF'
#!/usr/bin/env bash
set -euo pipefail

DOCKER_BIN=${DOCKER_BIN:-/usr/bin/docker}
DF_BIN=${DF_BIN:-df}
FAST_EXIT_PERCENT=${FAST_EXIT_PERCENT:-70}
HIGH_WATERMARK_PERCENT=${HIGH_WATERMARK_PERCENT:-75}
EMERGENCY_WATERMARK_PERCENT=${EMERGENCY_WATERMARK_PERCENT:-90}
DAILY_INTERVAL_SECONDS=${DAILY_INTERVAL_SECONDS:-82800}
PROTECT_WINDOW=${PROTECT_WINDOW:-2h}
BUILDKIT_CONTAINER=${BUILDKIT_CONTAINER:-buildx_buildkit_aiur-global-builder0}
BUILDKIT_HIGH_WATERMARK_MB=${BUILDKIT_HIGH_WATERMARK_MB:-200000}
BUILDKIT_KEEP_STORAGE_MB=${BUILDKIT_KEEP_STORAGE_MB:-100000}
BUILDKIT_EMERGENCY_KEEP_STORAGE_MB=${BUILDKIT_EMERGENCY_KEEP_STORAGE_MB:-50000}
STAMP_FILE=${STAMP_FILE:-/var/lib/docker-disk-monitor/last-daily-prune}
LOCK_FILE=${LOCK_FILE:-/run/docker-disk-monitor.lock}

mkdir -p "$(dirname "$LOCK_FILE")" "$(dirname "$STAMP_FILE")"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "docker-disk-monitor: another cleanup run is already in progress; exiting."
    exit 0
fi

if [ -n "${DOCKER_ROOT_OVERRIDE:-}" ]; then
    docker_root="$DOCKER_ROOT_OVERRIDE"
else
    docker_root=$("$DOCKER_BIN" info --format '{{.DockerRootDir}}' 2>/dev/null || true)
    if [ -z "$docker_root" ]; then
        echo "docker-disk-monitor: docker daemon is not reachable; exiting."
        exit 0
    fi
fi

fs_percent() {
    local path=$1 out pct
    if ! out=$(LC_ALL=C "$DF_BIN" --output=pcent "$path"); then
        echo "docker-disk-monitor: ERROR: failed to query disk usage for '$path'." >&2
        return 1
    fi
    pct=$(printf '%s\n' "$out" | awk 'NR==2 { gsub(/[^0-9]/, "", $1); print $1 }')
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -gt 100 ]; then
        echo "docker-disk-monitor: ERROR: unexpected df output for '$path': $out" >&2
        return 1
    fi
    printf '%s' "$((10#$pct))"
}

get_disk_percent() {
    local root_pct docker_pct
    root_pct=$(fs_percent /) || return 1
    if [ -d "$docker_root" ]; then
        docker_pct=$(fs_percent "$docker_root") || return 1
    else
        docker_pct=$root_pct
    fi
    if [ "$docker_pct" -gt "$root_pct" ]; then
        printf '%s' "$docker_pct"
    else
        printf '%s' "$root_pct"
    fi
}

buildkit_running() {
    local state
    state=$("$DOCKER_BIN" inspect -f '{{.State.Running}}' "$BUILDKIT_CONTAINER" 2>/dev/null || true)
    [ "$state" = "true" ]
}

get_buildkit_mb() {
    local du_out
    du_out=$("$DOCKER_BIN" exec "$BUILDKIT_CONTAINER" buildctl du 2>/dev/null || true)
    printf '%s\n' "$du_out" | awk '
        /^Total:/ {
            val = $2
            num = val
            sub(/[^0-9.].*$/, "", num)
            unit = val
            sub(/^[0-9.]+/, "", unit)
            unit = tolower(unit)
            if (num != "") {
                n = num + 0
                if (unit == "b") mb = n / 1000000
                else if (unit == "kb") mb = n / 1000
                else if (unit == "kib") mb = n * 1024 / 1000000
                else if (unit == "mb") mb = n
                else if (unit == "mib") mb = n * 1048576 / 1000000
                else if (unit == "gb") mb = n * 1000
                else if (unit == "gib") mb = n * 1073741824 / 1000000
                else if (unit == "tb") mb = n * 1000000
                else if (unit == "tib") mb = n * 1099511627776 / 1000000
                else mb = 0
                printf "%.0f\n", mb
                found = 1
                exit
            }
        }
        END { if (!found) print 0 }
    '
}

run_protected_prune() {
    "$DOCKER_BIN" system prune -a -f --filter "until=${PROTECT_WINDOW}"
    if buildkit_running; then
        "$DOCKER_BIN" exec "$BUILDKIT_CONTAINER" buildctl prune --all \
            --keep-storage "$BUILDKIT_KEEP_STORAGE_MB" \
            --keep-duration "$PROTECT_WINDOW" || true
    fi
}

run_emergency_prune_if_needed() {
    local post_pct
    post_pct=$(get_disk_percent)
    if [ "$post_pct" -ge "$EMERGENCY_WATERMARK_PERCENT" ]; then
        echo "docker-disk-monitor: disk usage still ${post_pct}% (>= ${EMERGENCY_WATERMARK_PERCENT}%) after protected prune; running emergency prune."
        "$DOCKER_BIN" system prune -a -f
        if buildkit_running; then
            "$DOCKER_BIN" exec "$BUILDKIT_CONTAINER" buildctl prune --all \
                --keep-storage "$BUILDKIT_EMERGENCY_KEEP_STORAGE_MB" || true
        fi
        post_pct=$(get_disk_percent)
    fi
    echo "docker-disk-monitor: cleanup complete; disk usage is now ${post_pct}% (docker_root=${docker_root})."
}

now=${NOW_EPOCH:-$(date +%s)}
daily_due=1
if [ -f "$STAMP_FILE" ]; then
    last_daily=$(cat "$STAMP_FILE" 2>/dev/null || true)
    if [[ "$last_daily" =~ ^[0-9]+$ ]] && [ $((now - last_daily)) -lt "$DAILY_INTERVAL_SECONDS" ]; then
        daily_due=0
    fi
fi

disk_pct=$(get_disk_percent)
buildkit_mb=0
has_buildkit=0
if buildkit_running; then
    has_buildkit=1
fi

if [ "$daily_due" -eq 0 ] && [ "$disk_pct" -lt "$FAST_EXIT_PERCENT" ]; then
    if [ "$has_buildkit" -eq 0 ]; then
        exit 0
    fi
    buildkit_mb=$(get_buildkit_mb)
    if [ "$buildkit_mb" -le "$BUILDKIT_HIGH_WATERMARK_MB" ]; then
        exit 0
    fi
elif [ "$has_buildkit" -eq 1 ]; then
    buildkit_mb=$(get_buildkit_mb)
fi

if [ "$daily_due" -eq 1 ]; then
    echo "docker-disk-monitor: daily cleanup due (disk=${disk_pct}%, docker_root=${docker_root}, buildkit=${buildkit_mb}MB); pruning data older than ${PROTECT_WINDOW}."
    run_protected_prune
    printf '%s\n' "$now" > "${STAMP_FILE}.tmp"
    mv -f "${STAMP_FILE}.tmp" "$STAMP_FILE"
    run_emergency_prune_if_needed
    exit 0
fi

if [ "$disk_pct" -ge "$HIGH_WATERMARK_PERCENT" ] || [ "$buildkit_mb" -gt "$BUILDKIT_HIGH_WATERMARK_MB" ]; then
    echo "docker-disk-monitor: watermark triggered (disk=${disk_pct}% >= ${HIGH_WATERMARK_PERCENT}% or buildkit=${buildkit_mb}MB > ${BUILDKIT_HIGH_WATERMARK_MB}MB; docker_root=${docker_root}); pruning data older than ${PROTECT_WINDOW}."
    run_protected_prune
    run_emergency_prune_if_needed
    exit 0
fi

echo "docker-disk-monitor: watch band (disk=${disk_pct}%, buildkit=${buildkit_mb}MB, docker_root=${docker_root}); below ${HIGH_WATERMARK_PERCENT}% watermark, skipping prune."
DISKMON_EOF

    # Keep the existing unit names so upgrades replace the old 23-hour timer.
    cat > "$temp_dir/docker-disk-monitor.service" <<'EOF'
[Unit]
Description=Check Docker disk usage and prune unused Docker data
After=docker.service

[Service]
Type=oneshot
ExecCondition=/usr/bin/systemctl is-active --quiet docker.service
ExecStart=/usr/local/bin/docker-disk-monitor.sh
User=root
EOF

    cat > "$temp_dir/docker-disk-monitor.timer" <<'EOF'
[Unit]
Description=Check Docker disk usage every 30 minutes and run daily cleanup

[Timer]
OnActiveSec=5m
OnUnitActiveSec=30m
RandomizedDelaySec=1m
Unit=docker-disk-monitor.service

[Install]
WantedBy=timers.target
EOF

    if ! sudo cmp -s "$temp_dir/docker-disk-monitor.sh" "/usr/local/bin/docker-disk-monitor.sh"; then
        sudo install -m 0755 "$temp_dir/docker-disk-monitor.sh" "/usr/local/bin/docker-disk-monitor.sh"
        changed=1
    fi

    for unit in docker-disk-monitor.service docker-disk-monitor.timer; do
        if ! sudo cmp -s "$temp_dir/$unit" "/etc/systemd/system/$unit"; then
            sudo install -m 0644 "$temp_dir/$unit" "/etc/systemd/system/$unit"
            changed=1
        fi
    done
    rm -rf "$temp_dir"

    if [ "$changed" -eq 1 ]; then
        sudo systemctl daemon-reload
        sudo systemctl enable docker-disk-monitor.timer
        sudo systemctl restart docker-disk-monitor.timer
    else
        # Starting an already active timer leaves its schedule unchanged.
        sudo systemctl enable --now docker-disk-monitor.timer
    fi
}

function create_secret() {
    local secret_name=$1
    if ! sudo docker secret ls --format '{{.Name}}' | grep -Fx "$secret_name" >/dev/null; then
        local secret_value
        if [ -t 0 ]; then
          read -rs -p "Enter value for secret '$secret_name': " secret_value
          echo
        else
          read -rs -p "Enter value for secret '$secret_name': " secret_value < /dev/tty
          echo
        fi

        printf '%s' "$secret_value" | sudo docker secret create "$secret_name" -
    fi
}

# Zot initializes OIDC during startup; an Authentik rollout can otherwise crash Zot
# and pause its Swarm update (observed on Global on 2026-10-16).
# Keep this guard identical across Boxes; only the persisted config path differs.
function wait_for_zot_oidc() {
    local config=$1 issuer discovery services details remaining
    local deadline=$((SECONDS + 600))
    local reason="OIDC discovery is not ready"

    if ! sudo test -f "$config"; then
        config="stage3/images/zot/default-config.json"
    fi
    if ! issuer=$(sudo jq -er '.http.auth.openid.providers.oidc.issuer | select(type == "string" and startswith("https://"))' "$config"); then
        print_error "Cannot read Zot's OIDC issuer from $config; refusing to update Zot."
        return 1
    fi
    discovery="${issuer%/}/.well-known/openid-configuration"

    while (( SECONDS < deadline )); do
        # A healthy response from the old Authentik task is not rollout completion.
        if [ -f stage3/stacks/authentik/docker-compose.yml ]; then
            if ! services=$(sudo timeout 10 docker stack services authentik --format '{{json .}}') ||
               ! details=$(printf '%s\n' "$services" | jq -ser 'map(.Name) | select(length > 0) | .[]' |
                   xargs sudo timeout 10 docker service inspect); then
                reason="cannot inspect the local Authentik stack"
            elif jq -e 'any(.[]; (.UpdateStatus.State // "") | test("paused|rollback"))' <<< "$details" >/dev/null; then
                print_error "Authentik update paused or rolled back; inspect docker stack ps authentik before retrying. Zot was not updated."
                return 1
            elif jq -e 'all(.[]; (.UpdateStatus.State // "") as $state | $state == "" or $state == "completed")' <<< "$details" >/dev/null &&
                 jq -se 'length > 0 and all(.[]; .Replicas | split("/") | length == 2 and .[0] == .[1] and (.[1] | tonumber) > 0)' <<< "$services" >/dev/null; then
                reason="OIDC discovery is not ready"
            else
                reason="local Authentik services are still converging"
            fi
        fi

        remaining=$((deadline - SECONDS))
        if (( remaining <= 0 )); then
            break
        fi
        if [ "$reason" = "OIDC discovery is not ready" ]; then
            if curl --fail --silent --show-error --connect-timeout 5 --max-time "$((remaining < 10 ? remaining : 10))" "$discovery" |
                jq -e --arg issuer "$issuer" '.issuer == $issuer and
                    ([.authorization_endpoint, .token_endpoint, .jwks_uri] |
                     all(.[]; type == "string" and startswith("https://")))' >/dev/null; then
                print_ok "Zot OIDC discovery is ready: $discovery"
                return 0
            fi
        fi
        print_warn "Waiting before updating Zot: $reason."
        remaining=$((deadline - SECONDS))
        if (( remaining > 0 )); then
            sleep "$((remaining < 5 ? remaining : 5))"
        fi
    done
    print_error "Timed out after 600s: $reason. Check Authentik and $discovery; Zot was not updated."
    return 1
}

stage0() {
    print_ok "Ensure packages needed are ready..."
    ensure_packages_needed_ready

    # Ensure has Nvidia GPU and have installed nvidia-container-toolkit
    print_ok "Ensure has Nvidia GPU and have installed..."
    if [ -f /usr/bin/nvidia-smi ]; then
        ensure_nvidia_gpu
    else
        print_warn "Nvidia GPU not found. Skipping Nvidia GPU configuration. GPU pass-through will not be available."
    fi

    # Tuning for better performance
    print_ok "Tuning for better performance..."
    better_performance

    # Setup docker auto clean
    print_ok "Setting up docker auto clean..."
    setup_docker_auto_clean

    print_ok "Deleting zombie vxlan interfaces..."
    for interface in $(ip -d link show | grep vx | grep DOWN | awk -F': ' '{print $2}'); do
      echo "Deleting zombie interface: $interface"
      sudo ip link delete $interface
    done
    judge "Deleting zombie vxlan interfaces"

    print_ok "Creating secrets..."
    while IFS= read -r file; do
      while IFS= read -r secret_name; do
        if [ -n "$secret_name" ]; then
          print_ok "Creating secret $secret_name..."
          create_secret "$secret_name"
        fi
      done < <(yq eval '.secrets | to_entries | .[] | select(.value.external == true) | .key' "$file")
    done < <(find ./stage* -name 'docker-compose.yml' -type f)

    print_ok "Creating networks..."
    subnet_third_octet=233
    external_networks=$(find ./stage* -name 'docker-compose.yml' -type f | xargs yq eval '.networks | to_entries | .[] | select(.value.external == true) | .key' 2>/dev/null | sort | uniq)
    for network in $external_networks; do
      if [ "$network" == "---" ]; then
        continue
      fi
      print_ok "Ensuring network $network exists..."
      ensure_overlay_network "$network" --subnet "10.${subnet_third_octet}.0.0/16" --opt com.docker.network.driver.mtu=1400
      subnet_third_octet=$((subnet_third_octet + 1))
    done

    print_ok "Creating data folders..."
    sudo mkdir -p /swarm-vol/docker-data /swarm-vol/containerd-data

    find . -name 'docker-compose.yml' | while read file; do
      awk '{if(/device:/) print $2}' "$file" | while read -r path; do
        if [ ! -d "$path" ]; then
            print_info "Creating directory: $path"
            sudo mkdir -p "$path"
        else
            : # no-op
        fi
      done
    done

    #=============================
    # Docker Daemon Configuration
    #=============================
    print_ok "Configuring docker daemon..."

    if [ ! -f /etc/containerd/config.toml ]; then
        sudo mkdir -p /etc/containerd
        sudo containerd config default | sudo tee /etc/containerd/config.toml > /dev/null
    fi
    old_hash_containerd=$(sha256sum /etc/containerd/config.toml | awk '{print $1}')
    sudo sed -i 's|^#\?root = .*|root = "/swarm-vol/containerd-data"|' /etc/containerd/config.toml

    if [ -f /etc/docker/daemon.json ]; then
        old_hash_daemon=$(sudo jq -cS . /etc/docker/daemon.json | sha256sum | awk '{print $1}')
    else
        old_hash_daemon=""
    fi

    if [ -f /etc/nvidia-container-runtime/config.toml ]; then
        old_hash_nvidia=$(sha256sum /etc/nvidia-container-runtime/config.toml | awk '{print $1}')
    else
        old_hash_nvidia=""
    fi

    docker_bridge_setting=""
    if [ -f /etc/docker/daemon.json ]; then
        docker_bridge_setting=$(sudo jq -r 'if .bip then "\"bip\": \(.bip | tojson)," else "" end' /etc/docker/daemon.json)
    fi

    if [ -f /usr/bin/nvidia-smi ]; then
      print_ok "Nvidia GPU detected. Configuring for Nvidia..."
      raw_gpu_output=$(valgrind /usr/bin/nvidia-smi -a 2> /dev/null || true)
      GPU_IDS=$(echo "$raw_gpu_output" | grep "GPU UUID" | awk '{print substr($4,5,36)}' || true)
      print_ok "Detected GPU UUIDs:"
      print_ok "$GPU_IDS"
      JSON_GPU_RESOURCES=""
      for ID in $GPU_IDS; do
          JSON_GPU_RESOURCES+="\"NVIDIA-GPU=$ID\","
      done
      JSON_GPU_RESOURCES=${JSON_GPU_RESOURCES%,}  # Remove trailing comma

      sudo tee /etc/docker/daemon.json > /dev/null <<EOF
{
  "mtu": 1400,
  "data-root": "/swarm-vol/docker-data",
  "insecure-registries": [
    "localhost:8080"
  ],
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "100m",
    "max-file": "3"
  },
  "userland-proxy": false,
  $docker_bridge_setting
  "default-ulimits": {
    "nofile": {
      "Name": "nofile",
      "Hard": 65536,
      "Soft": 65536
    }
  },
  "runtimes": {
    "nvidia": {
      "path": "/usr/bin/nvidia-container-runtime",
      "runtimeArgs": []
    }
  },
  "default-runtime": "nvidia",
  "node-generic-resources": [
    $JSON_GPU_RESOURCES
  ]
}
EOF

      sudo sed -i 's/#swarm-resource = "DOCKER_RESOURCE_GPU"/swarm-resource = "DOCKER_RESOURCE_GPU"/' /etc/nvidia-container-runtime/config.toml

    else
      print_warn "Nvidia GPU not found. Configuring standard docker daemon..."

      sudo tee /etc/docker/daemon.json > /dev/null <<EOF
{
  "mtu": 1400,
  "data-root": "/swarm-vol/docker-data",
  "insecure-registries": [
    "localhost:8080"
  ],
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "100m",
    "max-file": "3"
  },
  "userland-proxy": false,
  $docker_bridge_setting
  "default-ulimits": {
    "nofile": {
      "Name": "nofile",
      "Hard": 65536,
      "Soft": 65536
    }
  }
}
EOF
    fi

    new_hash_daemon=$(sudo jq -cS . /etc/docker/daemon.json | sha256sum | awk '{print $1}')
    if [ -f /etc/nvidia-container-runtime/config.toml ]; then
        new_hash_nvidia=$(sha256sum /etc/nvidia-container-runtime/config.toml | awk '{print $1}')
    else
        new_hash_nvidia=""
    fi

    new_hash_containerd=$(sha256sum /etc/containerd/config.toml | awk '{print $1}')
    if [ "$old_hash_containerd" != "$new_hash_containerd" ]; then
        print_warn "Containerd configuration changed. Restarting containerd service..."
        sudo systemctl restart containerd.service
    fi

    if [ "$old_hash_daemon" != "$new_hash_daemon" ] || [ "$old_hash_nvidia" != "$new_hash_nvidia" ] || [ "$old_hash_containerd" != "$new_hash_containerd" ]; then
        print_warn "Configuration files changed. Restarting docker service..."
        sudo systemctl restart docker.service
    else
        print_ok "Configuration files not changed."
    fi
    #=============================
    # Docker Daemon Configuration End
    #=============================

    ensure_docker_network

    sleep 3

    login_to_hub "docker.io" "registry:3" "PUBLIC_DOCKER_HUB_USERNAME" "PUBLIC_DOCKER_HUB_PASSWORD"
    sudo docker compose -f ./stage0/registry/docker-compose.yml up -d --pull always --no-recreate --remove-orphans


    print_ok "Make sure the registry is ready..."
    sleep 5 # Could not trust result in the first few seconds, because the old registry might still be running
    while curl -s http://localhost:8080/ > /dev/null; [ $? -ne 0 ]; do
        print_warn "Waiting for registry(http://localhost:8080/) to start..."
        sleep 1
    done
}

stage1() {
    sleep 3

    login_to_hub "docker.io" "ubuntu:26.04" "PUBLIC_DOCKER_HUB_USERNAME" "PUBLIC_DOCKER_HUB_PASSWORD"
    bash ./stage1/mirror.sh
}

stage2() {
    sleep 3

    rm -rf ./stage2/images/sites/discovered
    mkdir -p ./stage2/images/sites/discovered && \
        cp ./stage2/stacks/**/*.conf ./stage2/images/sites/discovered && \
        cp ./stage3/stacks/**/*.conf ./stage2/images/sites/discovered && \
        cp ./stage4/stacks/**/*.conf ./stage2/images/sites/discovered

    print_ok "Building local ubuntu..."
    sudo docker build ./stage2/images/ubuntu   -t localhost:8080/box_starting/local_ubuntu:latest
    sudo docker push localhost:8080/box_starting/local_ubuntu:latest
    print_ok "Building local frp..."
    sudo docker build ./stage2/images/frp      -t localhost:8080/box_starting/local_frp:latest
    sudo docker push localhost:8080/box_starting/local_frp:latest
    print_ok "Building local frp-monitor..."
    sudo docker build ./stage2/images/frp-monitor -t localhost:8080/box_starting/local_frp_monitor:latest
    sudo docker push localhost:8080/box_starting/local_frp_monitor:latest
    print_ok "Building local caddy..."
    sudo docker build ./stage2/images/sites    -t localhost:8080/box_starting/local_sites:latest
    sudo docker push localhost:8080/box_starting/local_sites:latest

    print_ok "Cleaning old docker-compose.yml..."
    rm -f ./stage2/stacks/incoming/docker-compose.yml

    print_ok "Generating docker-compose.yml with auto-discovered domains..."
    bash ./stage2/stacks/incoming/generate_compose.sh
    judge "Generate docker-compose.yml"

    print_ok "Starting incoming proxy..."
    deploy_stack stage2/stacks/incoming/docker-compose.yml incoming always

    print_ok "Make sure the caddy is ready..."
    sleep 5 # Could not trust result in the first few seconds, because the old registry might still be running
    while [ "$(curl -s -o /dev/null -w "%{http_code}" https://test.aiursoft.com)" != "200" ]; do
        print_warn "Waiting for caddy (https://test.aiursoft.com) to start... ETA: 25s"
        sleep 1
    done
}

stage3() {
    sleep 3


    print_ok "Building local zot..."
    sudo docker build ./stage3/images/zot -t localhost:8080/box_starting/local_zot:latest
    sudo docker push localhost:8080/box_starting/local_zot:latest

    print_ok "Building local puller..."
    sudo docker build ./stage3/images/puller -t localhost:8080/box_starting/local_puller:latest
    sudo docker push localhost:8080/box_starting/local_puller:latest
    print_ok "Building local puller_cn..."
    sudo docker build ./stage3/images/puller_cn -t localhost:8080/box_starting/local_puller_cn:latest
    sudo docker push localhost:8080/box_starting/local_puller_cn:latest
    print_ok "Building local puller_dockerhub..."
    sudo docker build ./stage3/images/puller_dockerhub -t localhost:8080/box_starting/local_puller_dockerhub:latest
    sudo docker push localhost:8080/box_starting/local_puller_dockerhub:latest

    print_ok "Building local aptmirror..."
    sudo docker build ./stage3/images/aptmirror -t localhost:8080/box_starting/local_aptmirror:latest
    sudo docker push localhost:8080/box_starting/local_aptmirror:latest

    print_ok "Building local ppamirror..."
    sudo docker build ./stage3/images/ppamirror -t localhost:8080/box_starting/local_ppamirror:latest
    sudo docker push localhost:8080/box_starting/local_ppamirror:latest

    print_ok "Starting Zot, Puller, ppamirror..."
    wait_for_zot_oidc /swarm-vol/ssd/zot-data/config/config.json
    deploy_stack stage3/stacks/zot/docker-compose.yml zot always
    sudo mkdir -p /swarm-vol/ssd/puller-data/sync_records_dockerhub /swarm-vol/ssd/puller-data/run_logs_dockerhub
    deploy_stack stage3/stacks/puller/docker-compose.yml puller always
    deploy_stack stage3/stacks/aptmirror/docker-compose.yml aptmirror always
    deploy_stack stage3/stacks/ppamirror/docker-compose.yml ppamirror always

    print_ok "Making sure the zot is ready..."
    sleep 5
    registry_host=$(get_env_value "REGISTRY_HOST")
    while [ "$(curl -s -o /dev/null -w "%{http_code}" "https://$registry_host")" != "200" ] || \
          [ "$(curl -s -A 'docker/29.1.3' -o /dev/null -w "%{http_code}" "https://$registry_host/v2/")" != "401" ]; do
        print_warn "Waiting for registry (https://$registry_host) to start... ETA: 25s"
        sleep 1
    done
}

prepare_business_stacks() {
    sleep 3

    login_to_hub "$(get_env_value "REGISTRY_HOST")" "$(get_env_value "REGISTRY_VERIFICATION_IMAGE")"

    print_ok "Building local runner..."
    sudo docker build --network=host ./stage4/images/runner -t localhost:8080/box_starting/local_runner:latest
    sudo docker push localhost:8080/box_starting/local_runner:latest

    print_ok "Building local worker..."
    sudo docker build --network=host ./stage4/images/worker -t localhost:8080/box_starting/local_worker:latest
    sudo docker push localhost:8080/box_starting/local_worker:latest

    print_ok "Building runner cleaner..."
    sudo docker build --network=host ./stage4/images/runner-cleaner -t localhost:8080/box_starting/local_runner_cleaner:latest
    sudo docker push localhost:8080/box_starting/local_runner_cleaner:latest

    print_ok "Building home power collector..."
    sudo docker build --network=host ./stage4/images/home-power-collector -t localhost:8080/box_starting/home_power_collector:latest
    sudo docker push localhost:8080/box_starting/home_power_collector:latest

    print_ok "Ensuring binfmt support for multi-arch builds..."
    if [ -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
        print_ok "QEMU binfmt already registered in kernel. Skipping."
    else
        print_warn "QEMU binfmt not found. Registering via tonistiigi/binfmt..."
        login_to_hub "docker.io" "tonistiigi/binfmt" "PUBLIC_DOCKER_HUB_USERNAME" "PUBLIC_DOCKER_HUB_PASSWORD"
        sudo docker run --privileged --rm tonistiigi/binfmt --install all
        print_ok "QEMU binfmt registered. Supported platforms:"
        ls /proc/sys/fs/binfmt_misc/ | grep qemu || true
    fi

    # /swarm-vol/ssd/click-house/config_override.xml
    print_ok "Copying ClickHouse config override file..."
    sudo cp ./stage4/stacks/clickhouse/users_override.xml /swarm-vol/ssd/click-house/users_override.xml || true
    sudo cp ./stage4/stacks/clickhouse/config_override.xml /swarm-vol/ssd/click-house/config_override.xml || true
    judge "Copying ClickHouse config override file"

    # /swarm-vol/ssd/grafana-data/grafana-config/provisioning/datasources/clickhouse.yaml
    print_ok "Copying Grafana ClickHouse datasource provisioning file..."
    sudo mkdir -p /swarm-vol/ssd/grafana-data/grafana-config/provisioning/datasources
    sudo cp ./stage4/stacks/grafana/clickhouse.yaml /swarm-vol/ssd/grafana-data/grafana-config/provisioning/datasources/clickhouse.yaml
    sudo chmod 644 /swarm-vol/ssd/grafana-data/grafana-config/provisioning/datasources/clickhouse.yaml
    judge "Copying Grafana ClickHouse datasource provisioning file"

    print_ok "Deploying business stacks..."
    service_count=$(sudo docker service ls --format '{{.Name}}' | wc -l | awk '{print $1}')
}

stage4() {
    local stack_name
    prepare_business_stacks
    for stack_name in "${STAGE4_STACKS[@]}"; do
        deploy_stack "stage4/stacks/$stack_name/docker-compose.yml" "$stack_name" always
        if (( service_count < 10 )); then
            sleep 10
        fi
    done
}

if (( TARGET_STAGE <= 0 )); then
    print_info "Stage 0: prepare the host and Swarm."
    stage0
fi

if (( TARGET_STAGE <= 1 )); then
    print_info "Stage 1: mirror base images."
    stage1
fi

if (( TARGET_STAGE <= 2 )); then
    print_info "Stage 2: deploy the incoming proxy."
    stage2
fi

if (( TARGET_STAGE <= 3 )); then
    print_info "Stage 3: deploy infrastructure services."
    stage3
fi

print_info "Stage 4: deploy business stacks."
stage4
