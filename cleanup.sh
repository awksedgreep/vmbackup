#!/bin/bash
set -o pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
CONFIG_FILE="$SCRIPT_DIR/config.sh"
APPARMOR_LOCAL="/etc/apparmor.d/local/abstractions/libvirt-qemu"

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root"
    exit 1
fi

if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1091
    . "$CONFIG_FILE"
fi

export LIBVIRT_DEFAULT_URI="${LIBVIRT_DEFAULT_URI:-qemu:///system}"

echo "Cleaning up vmbackup setup from $SCRIPT_DIR"

if [ "${FORCE:-0}" != "1" ]; then
    read -r -p "Remove cron, logs, local backups, and libvirt checkpoints? (y/N): " REPLY
    if [[ ! "$REPLY" =~ ^[Yy]$ ]]; then
        echo "Aborted."
        exit 1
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

if [ -n "$LOCAL_BACKUP_PATH" ]; then
    rm -rf -- "$LOCAL_BACKUP_PATH"
fi

rm -rf -- "${STATE_DIR:-/var/lib/vmbackup}"
rm -rf -- "${NBD_SOCKET_DIR:-/var/lib/libvirt/vmbackup}"
rm -rf -- "${RESTORE_WORK_DIR:-/var/tmp/vmrestore}"

if [ -f "$APPARMOR_LOCAL" ] && grep -q "Managed by vmbackup" "$APPARMOR_LOCAL" 2>/dev/null; then
    rm -f "$APPARMOR_LOCAL"
    echo "Removed AppArmor override"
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
rm -rf -- "${LEGACY_TEMP_DIR:-/var/lib/libvirt/backup}" "${LEGACY_QEMU_TEMP_DIR:-/var/lib/libvirt/qemu/backup}"

echo "Cleanup complete. Repo checkout at $SCRIPT_DIR was left in place."
