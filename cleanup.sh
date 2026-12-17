#!/bin/bash
set -o pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
CONFIG_FILE="$SCRIPT_DIR/config.sh"
APPARMOR_LOCAL="/etc/apparmor.d/local/abstractions/libvirt-qemu"
APPARMOR_BEGIN="# BEGIN vmbackup"
APPARMOR_END="# END vmbackup"
APPARMOR_LEGACY_HEADER="# Managed by vmbackup setup.sh"

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root"
    exit 1
fi

if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1091
    . "$CONFIG_FILE"
fi

export LIBVIRT_DEFAULT_URI="${LIBVIRT_DEFAULT_URI:-qemu:///system}"

shell_quote() {
    printf "'%s'" "${1//\'/\'\\\'\'}"
}

remote_ssh_cmd() {
    if [ -n "$RSYNC_SSH_KEY" ] && [ -f "$RSYNC_SSH_KEY" ]; then
        ssh -i "$RSYNC_SSH_KEY" "$@"
    else
        ssh "$@"
    fi
}

realpath_m() {
    if command -v realpath >/dev/null 2>&1 && realpath -m -- "$1" 2>/dev/null; then
        return 0
    fi
    if command -v readlink >/dev/null 2>&1 && readlink -m -- "$1" 2>/dev/null; then
        return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1" 2>/dev/null && return 0
    fi
    return 1
}

safe_removal_target() {
    local raw="$1" resolved repo_real

    [ -n "$raw" ] || return 1
    case "$raw" in
        /*) ;;
        *)
            echo "Refusing to remove non-absolute path: $raw" >&2
            return 1
            ;;
    esac

    resolved=$(realpath_m "$raw") || {
        echo "Unable to resolve path: $raw" >&2
        return 1
    }

    case "$resolved" in
        /|/bin|/boot|/dev|/etc|/home|/lib|/lib32|/lib64|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|/var/lib|/var/log|/var/tmp)
            echo "Refusing to remove unsafe path: $resolved" >&2
            return 1
            ;;
    esac

    repo_real=$(realpath_m "$SCRIPT_DIR") || repo_real="$SCRIPT_DIR"
    case "$repo_real/" in
        "$resolved"/*)
            echo "Refusing to remove path containing the repo checkout: $resolved" >&2
            return 1
            ;;
    esac

    if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$resolved" 2>/dev/null; then
        echo "Refusing to remove mount point: $resolved" >&2
        return 1
    fi

    printf '%s' "$resolved"
}

remove_path() {
    local raw="$1" resolved

    [ -n "$raw" ] || return 0
    if ! resolved=$(safe_removal_target "$raw"); then
        return 1
    fi
    if [ -e "$resolved" ] || [ -L "$resolved" ]; then
        echo "Removing $resolved"
        rm -rf -- "$resolved" || {
            echo "ERROR: failed to remove $resolved" >&2
            return 1
        }
    else
        echo "Already absent: $resolved"
    fi
}

read -r -d '' REMOTE_REMOVE_SNIPPET <<'RSCRIPT'
path="$1"
[ -n "$path" ] || { echo "Refusing to remove empty path" >&2; exit 1; }
case "$path" in
    /*) ;;
    *) echo "Refusing to remove non-absolute path: $path" >&2; exit 1 ;;
esac
resolved=""
if command -v realpath >/dev/null 2>&1; then
    resolved=$(realpath -m -- "$path" 2>/dev/null) || resolved=""
fi
if [ -z "$resolved" ] && command -v readlink >/dev/null 2>&1; then
    resolved=$(readlink -m -- "$path" 2>/dev/null) || resolved=""
fi
if [ -z "$resolved" ] && command -v python3 >/dev/null 2>&1; then
    resolved=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$path" 2>/dev/null) || resolved=""
fi
if [ -z "$resolved" ]; then
    echo "Unable to resolve remote path: $path" >&2
    exit 1
fi
case "$resolved" in
    /|/bin|/boot|/dev|/etc|/home|/lib|/lib32|/lib64|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|/var/lib|/var/log|/var/tmp)
        echo "Refusing to remove unsafe remote path: $resolved" >&2
        exit 1
        ;;
esac
if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$resolved" 2>/dev/null; then
    echo "Refusing to remove remote mount point: $resolved" >&2
    exit 1
fi
if [ -e "$resolved" ] || [ -L "$resolved" ]; then
    echo "Removing remote $resolved"
    rm -rf -- "$resolved" || { echo "ERROR: failed to remove remote $resolved" >&2; exit 1; }
else
    echo "Remote path already absent: $resolved"
fi
RSCRIPT

remote_remove_path() {
    local path="$1"
    [ -n "$path" ] || return 0
    printf '%s' "$REMOTE_REMOVE_SNIPPET" \
        | remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" "bash -s $(shell_quote "$path")"
}

strip_apparmor_override() {
    local tmp

    [ -f "$APPARMOR_LOCAL" ] || return 0
    if ! grep -qE '^(# BEGIN vmbackup|# Managed by vmbackup setup\.sh)$' "$APPARMOR_LOCAL" 2>/dev/null; then
        return 0
    fi

    tmp=$(mktemp) || {
        echo "ERROR: unable to create temporary file" >&2
        return 1
    }
    if ! awk -v begin="$APPARMOR_BEGIN" -v end="$APPARMOR_END" -v legacy="$APPARMOR_LEGACY_HEADER" '
        $0 == begin { skip = 1; next }
        skip && $0 == end { skip = 0; next }
        $0 == legacy { legacy_lines = 3; next }
        legacy_lines > 0 { legacy_lines--; next }
        !skip { print }
    ' "$APPARMOR_LOCAL" >"$tmp"; then
        rm -f "$tmp"
        echo "ERROR: unable to read $APPARMOR_LOCAL" >&2
        return 1
    fi

    if grep -q '[^[:space:]]' "$tmp"; then
        cat "$tmp" >"$APPARMOR_LOCAL" || {
            rm -f "$tmp"
            return 1
        }
        echo "Removed vmbackup AppArmor override block"
    else
        rm -f "$APPARMOR_LOCAL"
        echo "Removed AppArmor override"
    fi
    rm -f "$tmp"
}

LOCAL_REMOVAL_PATHS=()
[ -n "$LOCAL_BACKUP_PATH" ] && LOCAL_REMOVAL_PATHS+=("$LOCAL_BACKUP_PATH")
LOCAL_REMOVAL_PATHS+=(
    "${STATE_DIR:-/var/lib/vmbackup}"
    "${NBD_SOCKET_DIR:-/var/lib/libvirt/vmbackup}"
    "${RESTORE_WORK_DIR:-/var/tmp/vmrestore}"
    "${LEGACY_TEMP_DIR:-/var/lib/libvirt/backup}"
    "${LEGACY_QEMU_TEMP_DIR:-/var/lib/libvirt/qemu/backup}"
)

for path in "${LOCAL_REMOVAL_PATHS[@]}"; do
    if ! safe_removal_target "$path" >/dev/null; then
        echo "Aborting cleanup before removing anything." >&2
        exit 1
    fi
done

echo "Cleaning up vmbackup setup from $SCRIPT_DIR"

if [ "${FORCE:-0}" != "1" ]; then
    if [ -n "$REMOTE_HOST" ]; then
        read -r -p "Remove cron, logs, remote backups on $REMOTE_HOST, local state, and libvirt checkpoints? (y/N): " REPLY
    else
        read -r -p "Remove cron, logs, local backups, and libvirt checkpoints? (y/N): " REPLY
    fi
    if [[ ! "$REPLY" =~ ^[Yy]$ ]]; then
        echo "Aborted."
        exit 1
    fi
fi

if [ -n "$REMOTE_HOST" ]; then
    REMOTE_BACKUP_BASE="${REMOTE_BACKUP_PATH:-$LOCAL_BACKUP_PATH}"
    if [ -n "$REMOTE_BACKUP_BASE" ]; then
        if ! remote_remove_path "$REMOTE_BACKUP_BASE"; then
            echo "ERROR: failed to remove remote backup path: $REMOTE_BACKUP_BASE" >&2
            exit 1
        fi
    else
        echo "No remote backup path configured; skipping remote backup removal."
    fi
fi

rm -f /etc/cron.d/vmbackup /etc/cron.d/vm-backup /etc/cron.d/vm_backup
rm -f /var/lock/vm_backup.lock

# Checkpoints are domain state and outlive the backup files, so they have to be
# dropped explicitly or the next install inherits a broken chain.
for vm in $(virsh -c "$LIBVIRT_DEFAULT_URI" list --all --name 2>/dev/null); do
    [ -n "$vm" ] || continue
    for cp in $(virsh -c "$LIBVIRT_DEFAULT_URI" checkpoint-list "$vm" --name 2>/dev/null); do
        case "$cp" in
            virtnbdbackup*)
                virsh -c "$LIBVIRT_DEFAULT_URI" checkpoint-delete "$vm" "$cp" >/dev/null 2>&1 \
                    && echo "Deleted checkpoint $vm/$cp"
                ;;
        esac
    done
done

for path in "${LOCAL_REMOVAL_PATHS[@]}"; do
    remove_path "$path" || exit 1
done

if ! strip_apparmor_override; then
    echo "ERROR: failed to update AppArmor override" >&2
    exit 1
fi
if [ ! -f "$APPARMOR_LOCAL" ] || ! grep -qE '^(# BEGIN vmbackup|# Managed by vmbackup setup\.sh)$' "$APPARMOR_LOCAL" 2>/dev/null; then
    if command -v apparmor_parser >/dev/null 2>&1; then
        for profile in /etc/apparmor.d/libvirt/libvirt-*; do
            case "$profile" in
                *.files) continue ;;
            esac
            [ -f "$profile" ] || continue
            apparmor_parser -r "$profile" 2>/dev/null || true
        done
    fi
fi

rm -f -- "${LOGFILE:-/var/log/vm_backup.log}" "${RESTORE_LOGFILE:-/var/log/vm_restore.log}" "${RETENTION_LOGFILE:-/var/log/vm_retention.log}"

echo "Cleanup complete. Repo checkout at $SCRIPT_DIR was left in place."
