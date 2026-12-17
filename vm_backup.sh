#!/bin/bash
set -o pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
CONFIG_FILE="$SCRIPT_DIR/config.sh"

if [ ! -f "$CONFIG_FILE" ]; then
    echo "Missing config: $CONFIG_FILE"
    echo "Run $SCRIPT_DIR/setup.sh first."
    exit 1
fi

# shellcheck disable=SC1091
. "$CONFIG_FILE"

export LIBVIRT_DEFAULT_URI="${LIBVIRT_DEFAULT_URI:-qemu:///system}"
HYPERVISOR_HOSTNAME=$(hostname -s 2>/dev/null || hostname)

STATE_DIR="${STATE_DIR:-/var/lib/vmbackup}"
NBD_SOCKET_DIR="${NBD_SOCKET_DIR:-/var/lib/libvirt/vmbackup}"
FULL_BACKUP_DAY="${FULL_BACKUP_DAY:-0}"

if [ "$EUID" -ne 0 ]; then
    echo "Run as root"
    exit 1
fi

log() {
    echo "[$(date +"%Y-%m-%d %H:%M:%S")] $1" >>"$LOGFILE"
}

build_email_to_json() {
    printf '%s' "$ALERT_EMAIL_TO" | awk -F',' '
        BEGIN { printf "[" }
        {
            first = 1
            for (i = 1; i <= NF; i++) {
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)
                if ($i == "") {
                    continue
                }
                if (!first) {
                    printf ","
                }
                printf "\"%s\"", $i
                first = 0
            }
        }
        END { printf "]" }
    '
}

ntfy() {
    [ -n "$NTFY_URL" ] || return 0
    curl -fsS -H "Title: VM Backup Alert ($HYPERVISOR_HOSTNAME)" -d "$1" "$NTFY_URL" >/dev/null || true
}

notify() {
    [ -n "$RESEND_API_KEY" ] || return 0
    [ -n "$ALERT_EMAIL_FROM" ] || return 0
    [ -n "$ALERT_EMAIL_TO" ] || return 0
    local to_json
    to_json=$(build_email_to_json)
    [ "$to_json" != "[]" ] || return 0
    curl -fsS -H "Authorization: Bearer $RESEND_API_KEY" \
        -H "Content-Type: application/json" \
        -d "{\"from\":\"$ALERT_EMAIL_FROM\",\"to\":$to_json,\"subject\":\"VM Backup [$HYPERVISOR_HOSTNAME]\",\"text\":\"$1\"}" \
        https://api.resend.com/emails >/dev/null || true
}

report_failure() {
    local message="$1"
    log "$message"
    ntfy "$message"
    notify "$message"
}

remote_ssh_cmd() {
    if [ -n "$RSYNC_SSH_KEY" ] && [ -f "$RSYNC_SSH_KEY" ]; then
        ssh -i "$RSYNC_SSH_KEY" "$@"
    else
        ssh "$@"
    fi
}

shell_quote() {
    printf "'%s'" "${1//\'/\'\\\'\'}"
}

# Backups land on REMOTE_HOST when configured, otherwise under LOCAL_BACKUP_PATH.
if [ -n "$REMOTE_HOST" ]; then
    BACKUP_BASE="${REMOTE_BACKUP_PATH:-$LOCAL_BACKUP_PATH}"
else
    BACKUP_BASE="$LOCAL_BACKUP_PATH"
fi

# stdin is closed on these control calls so ssh cannot swallow input belonging
# to an enclosing loop. The data stream below deliberately keeps its stdin.
target_mkdir() {
    local dir="$1"
    if [ -n "$REMOTE_HOST" ]; then
        remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" "mkdir -p $(shell_quote "$dir")" </dev/null
    else
        mkdir -p "$dir"
    fi
}

target_rm() {
    local path="$1"
    if [ -n "$REMOTE_HOST" ]; then
        remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" "rm -f $(shell_quote "$path")" </dev/null || true
    else
        rm -f -- "$path" || true
    fi
}

target_size() {
    local path="$1"
    if [ -n "$REMOTE_HOST" ]; then
        remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" "stat -c %s $(shell_quote "$path") 2>/dev/null" </dev/null 2>/dev/null
    else
        stat -c %s "$path" 2>/dev/null
    fi
}

target_has_full() {
    local dir="$1"
    if [ -n "$REMOTE_HOST" ]; then
        remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" \
            "test -d $(shell_quote "$dir") && find $(shell_quote "$dir") -mindepth 1 -maxdepth 1 -type f -name 'full-*.zip' -print -quit | grep -q ." \
            </dev/null
    else
        [ -d "$dir" ] && [ -n "$(find "$dir" -mindepth 1 -maxdepth 1 -type f -name 'full-*.zip' -print -quit 2>/dev/null)" ]
    fi
}

target_validate() {
    local path="$1"
    if [ -n "$REMOTE_HOST" ]; then
        remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" \
            "if command -v python3 >/dev/null 2>&1; then python3 -m zipfile -t $(shell_quote "$path"); elif command -v unzip >/dev/null 2>&1; then unzip -tqq $(shell_quote "$path"); else echo 'no zip validator (python3 or unzip) on remote host' >&2; exit 127; fi" \
            </dev/null
    else
        python3 -m zipfile -t "$path"
    fi
}

# Decide whether this run needs a fresh full backup. Incrementals are only
# valid while the libvirt checkpoint chain and the recorded chain directory
# both still exist, so any doubt resolves to full.
select_level() {
    local vm="$1" vm_state="$2" chain_file="$3"
    local today last_full checkpoint_list chain chain_dir

    if [ ! -s "$chain_file" ]; then
        printf 'full'
        return
    fi

    if [ -e "$vm_state/needs_full" ]; then
        log "$vm: previous run did not complete, forcing full"
        printf 'full'
        return
    fi

    chain=$(cat "$chain_file" 2>/dev/null)
    chain_dir="$BACKUP_BASE/$vm/$chain"
    if [ -z "$chain" ] || ! target_has_full "$chain_dir"; then
        log "$vm: recorded chain $chain is missing or has no full, forcing full"
        printf 'full'
        return
    fi

    # Captured rather than piped into grep: under "set -o pipefail" a short
    # reader exits first, virsh dies on SIGPIPE, and the pipeline reports
    # failure even though the checkpoints are perfectly healthy.
    checkpoint_list=$(virsh -c "$LIBVIRT_DEFAULT_URI" checkpoint-list "$vm" --name 2>/dev/null)
    if [ -z "${checkpoint_list//[[:space:]]/}" ]; then
        log "$vm: no libvirt checkpoints present, forcing full"
        printf 'full'
        return
    fi

    today=$(date +%w)
    last_full=$(cat "$vm_state/last_full_date" 2>/dev/null)
    if [ "$today" = "$FULL_BACKUP_DAY" ] && [ "$last_full" != "$(date +%F)" ]; then
        printf 'full'
        return
    fi

    printf 'inc'
}

backup_vm() {
    local vm="$1"
    local vm_state="$STATE_DIR/$vm"
    local ckpt_dir="$vm_state/checkpoints"
    local chain_file="$vm_state/current_chain"
    local socket="$NBD_SOCKET_DIR/$vm.sock"
    local level ts chain chain_dir dest size st_backup st_write
    local -a cmd pipe_status

    mkdir -p "$vm_state" "$ckpt_dir"

    level=$(select_level "$vm" "$vm_state" "$chain_file")
    ts=$(date +"%Y%m%d-%H%M%S")

    if [ "$level" = "full" ]; then
        chain="chain-$ts"
        # A full backup resets the libvirt checkpoint chain, so stale
        # checkpoint metadata from the previous chain must not linger.
        rm -f -- "$ckpt_dir"/*.xml "$vm_state/$vm.cpt"
    else
        chain=$(cat "$chain_file")
    fi

    chain_dir="$BACKUP_BASE/$vm/$chain"
    dest="$chain_dir/$level-$ts.zip"

    if ! target_mkdir "$chain_dir" >>"$LOGFILE" 2>&1; then
        report_failure "Backup fail $vm: unable to create $chain_dir"
        return 1
    fi

    # Cleared only after the stream is confirmed written; a crash between
    # here and then leaves the marker so the next run re-baselines.
    touch "$vm_state/needs_full"
    rm -f -- "$socket" "$vm_state"/backup.*.log

    cmd=(virtnbdbackup -d "$vm" -l "$level" -n -o - -C "$ckpt_dir" -f "$socket")
    if [ "${COMPRESS:-yes}" = "yes" ]; then
        cmd+=(-z)
    fi

    log "Backup $vm level=$level -> $chain/$level-$ts.zip"

    # virtnbdbackup writes <vm>.cpt and its per-run log relative to the
    # working directory when streaming to stdout, so it must run inside the
    # per-VM state directory for the chain to stay coherent between runs.
    if [ -n "$REMOTE_HOST" ]; then
        ( cd "$vm_state" && exec "${cmd[@]}" 2>>"$LOGFILE" ) \
            | remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" "cat > $(shell_quote "$dest")"
        # PIPESTATUS is rebuilt by every command, including a plain
        # assignment, so both stages must be copied out in one go or the
        # second read returns empty and the write check silently passes.
        pipe_status=("${PIPESTATUS[@]}")
        st_backup=${pipe_status[0]}
        st_write=${pipe_status[1]}
    else
        ( cd "$vm_state" && exec "${cmd[@]}" 2>>"$LOGFILE" ) >"$dest"
        st_backup=$?
        st_write=0
    fi

    rm -f -- "$socket"

    if [ "$st_backup" -ne 0 ] || [ "$st_write" -ne 0 ]; then
        report_failure "Backup fail $vm ($level): virtnbdbackup=$st_backup write=$st_write"
        target_rm "$dest"
        return 1
    fi

    size=$(target_size "$dest")
    if [ -z "$size" ] || [ "$size" -lt 1024 ]; then
        report_failure "Backup fail $vm ($level): output missing or truncated (${size:-0} bytes)"
        target_rm "$dest"
        return 1
    fi

    if ! target_validate "$dest" >>"$LOGFILE" 2>&1; then
        report_failure "Backup fail $vm ($level): archive validation failed"
        target_rm "$dest"
        return 1
    fi

    if [ "$level" = "full" ]; then
        printf '%s\n' "$chain" >"$chain_file"
        date +%F >"$vm_state/last_full_date"
    fi

    rm -f -- "$vm_state/needs_full"
    log "$vm OK ($level, $size bytes)"
    RUN_SUMMARY="${RUN_SUMMARY:+$RUN_SUMMARY, }$vm ($level)"
    return 0
}

exec 200>/var/lock/vm_backup.lock
flock -n 200 || { log "Already running"; exit 1; }
trap 'flock -u 200' EXIT

if ! command -v virtnbdbackup >/dev/null 2>&1; then
    report_failure "Backup aborted: virtnbdbackup not installed"
    exit 1
fi

if { [ -n "$NTFY_URL" ] || { [ -n "$RESEND_API_KEY" ] && [ -n "$ALERT_EMAIL_FROM" ] && [ -n "$ALERT_EMAIL_TO" ]; }; } &&
    ! command -v curl >/dev/null 2>&1; then
    log "Backup aborted: curl not installed (required for configured alerts)"
    echo "ERROR: curl not installed (required for configured alerts)" >&2
    exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
    report_failure "Backup aborted: python3 not installed (required for archive validation)"
    exit 1
fi

if [ -n "$REMOTE_HOST" ] && ! command -v ssh >/dev/null 2>&1; then
    report_failure "Backup aborted: ssh not installed"
    exit 1
fi

mkdir -p "$STATE_DIR"
if [ ! -d "$NBD_SOCKET_DIR" ]; then
    report_failure "Backup aborted: $NBD_SOCKET_DIR missing, run setup.sh"
    exit 1
fi

if [ -z "$REMOTE_HOST" ]; then
    mkdir -p "$LOCAL_BACKUP_PATH"
fi

log "Starting virtnbdbackup run"

if [ "$#" -gt 0 ]; then
    VMLIST="$*"
    log "Restricting run to: $VMLIST"
else
    VMLIST=$(virsh -c "$LIBVIRT_DEFAULT_URI" list --state-running | awk 'NR>2 && $1 ~ /^[0-9]+$/ {print $2}')
fi
[ -z "$VMLIST" ] && { log "No running VMs"; exit 0; }

vm_count=$(echo "$VMLIST" | wc -w | tr -d ' ')
success=0
failed_vms=""
RUN_SUMMARY=""

# Unquoted on purpose: collapses the newline-separated list onto one log line.
# shellcheck disable=SC2086
log "Running VMs: $(echo $VMLIST)"

for VM in $VMLIST; do
    if backup_vm "$VM"; then
        success=$((success + 1))
    else
        failed_vms="$failed_vms $VM"
    fi
done

log "Done: success $success / $vm_count"

if [ "$success" -ne "$vm_count" ]; then
    report_failure "Backup incomplete: $success/$vm_count OK on $HYPERVISOR_HOSTNAME. Failed:$failed_vms. Succeeded: ${RUN_SUMMARY:-none}"
    exit 1
fi

# Naming each VM and its level makes a one-VM manual run obviously different
# from a full nightly sweep at a glance.
notify "Backup complete on $HYPERVISOR_HOSTNAME: $success/$vm_count VMs - ${RUN_SUMMARY:-none}"
