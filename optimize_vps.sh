#!/bin/bash
# optimize_vps.sh: tune a small, low-budget VPS (Debian/Ubuntu) to run a
# Remnawave panel or node.
#
#   optimize_vps.sh            interactive: asks before each step
#   optimize_vps.sh --yes      apply every step with its default answer
#   optimize_vps.sh --status   show memory, swap and tuning state, change nothing
#   optimize_vps.sh --revert   undo everything this script changed
#
# Every change lives in its own drop-in file or is recorded in a state file,
# so --revert can undo it without touching anything else on the box.
# Output of every command is shown and appended to $LOG_FILE.

set -u

LOG_FILE="/var/log/optimize_vps.log"
STATE_DIR="/var/lib/remnawave-optimize"
STATE_FILE="${STATE_DIR}/state"

SYSCTL_FILE="/etc/sysctl.d/97-remnawave-optimize.conf"
MODULES_FILE="/etc/modules-load.d/remnawave-optimize.conf"
JOURNALD_FILE="/etc/systemd/journald.conf.d/remnawave-optimize.conf"
SWAP_FILE="/swapfile"

# Services that idle on stock cloud images and do nothing on a proxy box.
# Only the ones present AND enabled are offered.
OPTIONAL_UNITS=(
    multipathd.service multipathd.socket
    ModemManager.service
    packagekit.service
    apport.service
    fwupd.service fwupd-refresh.timer
    udisks2.service
    avahi-daemon.service avahi-daemon.socket
    cups.service cups.socket cups-browsed.service
    bluetooth.service
    motd-news.timer
)

C_RESET="\033[0m"; C_GREEN="\033[1;32m"; C_YELLOW="\033[1;33m"; C_RED="\033[1;31m"; C_WHITE="\033[1;37m"

ASSUME_YES=false
MODE="apply"
for arg in "$@"; do
    case "$arg" in
        -y|--yes) ASSUME_YES=true ;;
        --status) MODE="status" ;;
        --revert) MODE="revert" ;;
        -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $arg (see --help)" >&2; exit 2 ;;
    esac
done

info()  { echo -e "${C_GREEN}$*${C_RESET}"; }
warn()  { echo -e "${C_YELLOW}$*${C_RESET}"; }
fail()  { echo -e "${C_RED}$*${C_RESET}" >&2; exit 1; }
title() { echo; echo -e "${C_WHITE}== $* ==${C_RESET}"; }

# Show output and append it to the log; keep the command's exit status.
log_run() {
    printf '\n[%s] $ %s\n' "$(date '+%F %T')" "$*" >> "$LOG_FILE"
    "$@" 2>&1 | tee -a "$LOG_FILE"
    return "${PIPESTATUS[0]}"
}

# ask "question" y|n  -> 0 for yes. --yes takes the default without asking.
ask() {
    local q="$1" def="${2:-y}" hint ans
    [ "$def" = "y" ] && hint="[Y/n]" || hint="[y/N]"
    if [ "$ASSUME_YES" = true ]; then
        echo -e "${C_YELLOW}[?]${C_RESET} $q $hint $def"
        [ "$def" = "y" ]
        return
    fi
    while true; do
        printf '%b %s %s ' "${C_YELLOW}[?]${C_RESET}" "$q" "$hint"
        read -r ans || ans=""
        ans="${ans,,}"
        [ -z "$ans" ] && ans="$def"
        case "$ans" in
            y|yes|д|да) return 0 ;;
            n|no|н|нет) return 1 ;;
        esac
    done
}

state_add() { mkdir -p "$STATE_DIR"; grep -qxF "$1" "$STATE_FILE" 2>/dev/null || echo "$1" >> "$STATE_FILE"; }
state_has() { grep -qxF "$1" "$STATE_FILE" 2>/dev/null; }

mem_mb()  { awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo; }
swap_mb() { awk '/^SwapTotal:/{print int($2/1024)}' /proc/meminfo; }
in_container() { command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container --quiet; }

# ---------------------------------------------------------------- checks
[ "$(id -u)" -eq 0 ] || fail "Run as root."
[ -r /etc/os-release ] && . /etc/os-release
case "${ID:-}" in
    debian|ubuntu) ;;
    *) warn "Tested on Debian and Ubuntu only; detected '${ID:-unknown}'." ;;
esac
command -v systemctl >/dev/null 2>&1 || fail "systemd is required."
touch "$LOG_FILE" 2>/dev/null || LOG_FILE="/tmp/optimize_vps.log"
printf '\n===== optimize_vps.sh %s (%s) =====\n' "$MODE" "$(date '+%F %T')" >> "$LOG_FILE"

# ---------------------------------------------------------------- status
show_status() {
    title "System"
    echo "RAM: $(mem_mb) MB   Swap: $(swap_mb) MB   CPUs: $(nproc)"
    echo "Virtualization: $(systemd-detect-virt 2>/dev/null || echo unknown)"
    df -h / | awk 'NR==2{print "Root disk: "$3" used of "$2" ("$5"), "$4" free"}'
    title "Kernel tuning"
    local k
    for k in net.ipv4.tcp_congestion_control net.core.default_qdisc vm.swappiness \
             vm.vfs_cache_pressure vm.overcommit_memory net.core.somaxconn \
             net.ipv4.tcp_fastopen net.netfilter.nf_conntrack_max; do
        printf '  %-38s %s\n' "$k" "$(sysctl -n "$k" 2>/dev/null || echo n/a)"
    done
    if [ -r /proc/sys/net/netfilter/nf_conntrack_count ]; then
        printf '  %-38s %s\n' "conntrack entries in use" "$(cat /proc/sys/net/netfilter/nf_conntrack_count)"
    fi
    title "Logs"
    journalctl --disk-usage 2>/dev/null | sed 's/^/  /'
    title "Applied by this script"
    if [ -s "$STATE_FILE" ]; then sed 's/^/  /' "$STATE_FILE"; else echo "  nothing recorded"; fi
    [ -f "$SYSCTL_FILE" ] && echo "  sysctl drop-in: $SYSCTL_FILE"
    [ -f "$JOURNALD_FILE" ] && echo "  journald drop-in: $JOURNALD_FILE"
}

# ---------------------------------------------------------------- steps
step_swap() {
    title "Swap"
    local ram swap size fs avail
    ram=$(mem_mb); swap=$(swap_mb)
    echo "RAM: ${ram} MB, swap: ${swap} MB"

    if [ "$swap" -gt 0 ]; then
        info "Swap already present, skipping."
        return 0
    fi
    if in_container; then
        warn "Running in a container (OpenVZ/LXC): swap is managed by the host, skipping."
        return 0
    fi
    if [ -e "$SWAP_FILE" ]; then
        warn "$SWAP_FILE exists but is not active; leaving it alone."
        return 0
    fi

    # 2 GB for small boxes (where it matters most), 1 GB otherwise.
    if [ "$ram" -lt 2048 ]; then size=2048; else size=1024; fi
    fs=$(stat -f -c %T / 2>/dev/null)
    case "$fs" in
        btrfs|zfs) warn "Root filesystem is $fs: a plain swap file does not work there, skipping."; return 0 ;;
    esac
    avail=$(df -Pm / | awk 'NR==2{print $4}')
    if [ "$avail" -lt $((size + 1536)) ]; then
        size=1024
        if [ "$avail" -lt $((size + 1536)) ]; then
            warn "Only ${avail} MB free on /, not enough for a swap file, skipping."
            return 0
        fi
    fi

    local def=y
    [ "$ram" -ge 4096 ] && def=n
    ask "Create a ${size} MB swap file at $SWAP_FILE? (prevents OOM kills during image pulls and load spikes)" "$def" || return 0

    if ! log_run fallocate -l "${size}M" "$SWAP_FILE"; then
        rm -f "$SWAP_FILE"
        log_run dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$size" status=progress || { rm -f "$SWAP_FILE"; warn "Could not create the swap file."; return 0; }
    fi
    chmod 600 "$SWAP_FILE"
    log_run mkswap "$SWAP_FILE" || { rm -f "$SWAP_FILE"; warn "mkswap failed."; return 0; }
    if ! log_run swapon "$SWAP_FILE"; then
        # Some filesystems (older XFS) reject fallocated swap files: retry with real blocks
        log_run swapoff "$SWAP_FILE" 2>/dev/null
        rm -f "$SWAP_FILE"
        log_run dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$size" status=progress \
            && chmod 600 "$SWAP_FILE" && log_run mkswap "$SWAP_FILE" && log_run swapon "$SWAP_FILE" \
            || { rm -f "$SWAP_FILE"; warn "swapon failed; the provider may not allow swap."; return 0; }
    fi
    grep -qE "^${SWAP_FILE}[[:space:]]" /etc/fstab || echo "${SWAP_FILE} none swap sw 0 0" >> /etc/fstab
    state_add "swap=${SWAP_FILE}"
    info "Swap enabled: $(swap_mb) MB."
}

step_sysctl() {
    title "Kernel memory and network tuning"
    local ram rbuf conntrack
    ram=$(mem_mb)
    # Socket buffer ceiling and conntrack table sized to the RAM available
    if [ "$ram" -lt 1024 ]; then rbuf=8388608; conntrack=65536
    elif [ "$ram" -lt 4096 ]; then rbuf=16777216; conntrack=131072
    else rbuf=33554432; conntrack=262144; fi

    cat <<EOF
Writes $SYSCTL_FILE with:
  - low swappiness (swap only under real pressure), keep inode/dentry cache
  - vm.overcommit_memory=1 (what the panel's Valkey asks for, so its background saves don't fail)
  - bigger accept/SYN queues, TCP Fast Open, no slow start after idle,
    MTU probing, lower unsent-buffer latency (pairs with the BBR the installer enables)
  - shorter FIN/keepalive timers so dead client connections are dropped sooner
  - conntrack table of ${conntrack} entries (ufw tracks every proxied connection;
    a full table silently drops new ones)
EOF
    ask "Apply kernel tuning?" y || return 0

    mkdir -p /etc/sysctl.d
    cat > "$SYSCTL_FILE" <<EOF
# Written by optimize_vps.sh. Remove this file (or run --revert) to undo.

# Memory
vm.swappiness = 10
vm.vfs_cache_pressure = 50
vm.overcommit_memory = 1

# Connection queues
net.core.somaxconn = 4096
net.core.netdev_max_backlog = 8192
net.ipv4.tcp_max_syn_backlog = 8192

# TCP behaviour for long-lived proxy connections
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5

# Socket buffers (autotuned up to this ceiling)
net.core.rmem_max = ${rbuf}
net.core.wmem_max = ${rbuf}
net.ipv4.tcp_rmem = 4096 131072 ${rbuf}
net.ipv4.tcp_wmem = 4096 65536 ${rbuf}

# Connection tracking (ufw)
net.netfilter.nf_conntrack_max = ${conntrack}
net.netfilter.nf_conntrack_tcp_timeout_established = 7200
EOF
    # Load nf_conntrack at boot before systemd-sysctl runs; otherwise the
    # conntrack keys don't exist yet and are silently skipped until reboot+ufw.
    mkdir -p /etc/modules-load.d
    echo "nf_conntrack" > "$MODULES_FILE"
    log_run modprobe nf_conntrack || true

    # -e: keys a container kernel doesn't expose are skipped, not fatal
    state_add "sysctl=${SYSCTL_FILE}"
    if log_run sysctl -e -p "$SYSCTL_FILE"; then
        info "Kernel tuning applied."
    else
        warn "Some keys were refused (container or provider kernel limits); the rest are applied."
    fi
}

step_journald() {
    title "System journal size"
    journalctl --disk-usage 2>/dev/null
    ask "Cap the journal at 100 MB on disk and 32 MB in RAM?" y || return 0
    mkdir -p "$(dirname "$JOURNALD_FILE")"
    cat > "$JOURNALD_FILE" <<'EOF'
# Written by optimize_vps.sh
[Journal]
SystemMaxUse=100M
SystemMaxFileSize=20M
RuntimeMaxUse=32M
MaxRetentionSec=2week
EOF
    log_run systemctl restart systemd-journald
    log_run journalctl --vacuum-size=100M
    state_add "journald=${JOURNALD_FILE}"
    info "Journal capped."
}

step_services() {
    title "Idle services"
    local unit candidates=()
    for unit in "${OPTIONAL_UNITS[@]}"; do
        systemctl is-enabled --quiet "$unit" 2>/dev/null && candidates+=("$unit")
    done

    # snapd holds 50-100 MB RAM; only offered when no real snap is installed
    # (a snap-packaged Docker, for example, must keep it).
    if systemctl is-enabled --quiet snapd.service 2>/dev/null && command -v snap >/dev/null 2>&1; then
        if ! snap list 2>/dev/null | awk 'NR>1{print $1}' | grep -qvE '^(core[0-9]*|snapd|bare)$'; then
            candidates+=(snapd.service snapd.socket snapd.seeded.service)
        else
            warn "snapd kept: installed snaps depend on it."
        fi
    fi

    if [ "${#candidates[@]}" -eq 0 ]; then
        info "No idle services found."
        return 0
    fi
    echo "Enabled but not needed on a proxy server:"
    printf '  %s\n' "${candidates[@]}"
    ask "Stop and disable them? (reversible with --revert)" y || return 0
    for unit in "${candidates[@]}"; do
        if log_run systemctl disable --now "$unit"; then
            state_add "unit=${unit}"
        fi
    done
    info "Services disabled."
}

step_mandb() {
    title "man-db auto-update"
    [ -e /var/lib/man-db/auto-update ] || { info "Already off."; return 0; }
    echo "man-db rebuilds its index after every apt install: on a slow vCPU that adds"
    echo "seconds to minutes per install and the pages are rarely read on a server."
    ask "Turn off man-db index rebuilds?" y || return 0
    rm -f /var/lib/man-db/auto-update
    echo "man-db man-db/auto-update boolean false" | debconf-set-selections 2>>"$LOG_FILE"
    state_add "mandb=off"
    info "man-db rebuilds off."
}

step_cleanup() {
    title "Disk cleanup"
    df -h / | awk 'NR==2{print "Root disk: "$4" free of "$2}'
    ask "Remove unused packages, the apt cache and dangling Docker images/build cache?" y || return 0
    log_run apt-get -o DPkg::Lock::Timeout=300 autoremove -y --purge
    log_run apt-get clean
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        # dangling only: images in use or tagged are kept
        log_run docker image prune -f
        log_run docker builder prune -f
    fi
    df -h / | awk 'NR==2{print "Root disk now: "$4" free of "$2}'
}

# ---------------------------------------------------------------- revert
do_revert() {
    title "Reverting optimize_vps.sh changes"
    if [ ! -s "$STATE_FILE" ] && [ ! -f "$SYSCTL_FILE" ] && [ ! -f "$JOURNALD_FILE" ]; then
        info "Nothing to revert."
        return 0
    fi
    ask "Undo all recorded changes?" y || return 0

    local line unit
    while IFS= read -r line; do
        case "$line" in
            unit=*)
                unit="${line#unit=}"
                log_run systemctl enable --now "$unit" || warn "Could not re-enable $unit"
                ;;
            swap=*)
                log_run swapoff "${line#swap=}" || true
                sed -i "\|^${line#swap=}[[:space:]]|d" /etc/fstab
                rm -f "${line#swap=}"
                ;;
            mandb=off)
                touch /var/lib/man-db/auto-update
                echo "man-db man-db/auto-update boolean true" | debconf-set-selections 2>>"$LOG_FILE"
                ;;
        esac
    done < <(cat "$STATE_FILE" 2>/dev/null)

    if [ -f "$SYSCTL_FILE" ]; then
        rm -f "$SYSCTL_FILE" "$MODULES_FILE"
        # Reload every remaining drop-in; values only set by our file keep
        # their current runtime value until reboot.
        log_run sysctl --system >/dev/null
        warn "Kernel tuning file removed; its values fully reset at the next reboot."
    fi
    if [ -f "$JOURNALD_FILE" ]; then
        rm -f "$JOURNALD_FILE"
        log_run systemctl restart systemd-journald
    fi
    rm -f "$STATE_FILE"
    info "Reverted."
}

# ---------------------------------------------------------------- main
case "$MODE" in
    status) show_status ;;
    revert) do_revert ;;
    apply)
        echo "Log: $LOG_FILE"
        step_swap
        step_sysctl
        step_journald
        step_services
        step_mandb
        step_cleanup
        show_status
        echo
        info "Done. Nothing here needs a reboot; run '$0 --revert' to undo."
        ;;
esac
