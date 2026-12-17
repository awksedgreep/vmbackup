#!/bin/bash
set -o pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
CONFIG_FILE="$SCRIPT_DIR/config.sh"
CRON_FILE="/etc/cron.d/vmbackup"
APPARMOR_LOCAL="/etc/apparmor.d/local/abstractions/libvirt-qemu"

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root"
    exit 1
fi

PREPARE_ONLY=0
if [ "${1:-}" = "--prepare" ]; then
    PREPARE_ONLY=1
fi

NBD_SOCKET_DIR_DEFAULT="/var/lib/libvirt/vmbackup"
STATE_DIR_DEFAULT="/var/lib/vmbackup"
APPARMOR_BEGIN="# BEGIN vmbackup"
APPARMOR_END="# END vmbackup"
APPARMOR_LEGACY_HEADER="# Managed by vmbackup setup.sh"

write_apparmor_override() {
    local socket_dir="$1"
    local tmp

    tmp=$(mktemp) || {
        echo "ERROR: unable to create temporary file"
        return 1
    }

    if [ -f "$APPARMOR_LOCAL" ]; then
        if ! awk -v begin="$APPARMOR_BEGIN" -v end="$APPARMOR_END" -v legacy="$APPARMOR_LEGACY_HEADER" '
            $0 == begin { skip = 1; next }
            skip && $0 == end { skip = 0; next }
            $0 == legacy { legacy_lines = 3; next }
            legacy_lines > 0 { legacy_lines--; next }
            !skip { print }
        ' "$APPARMOR_LOCAL" >"$tmp"; then
            rm -f "$tmp"
            echo "ERROR: unable to read $APPARMOR_LOCAL"
            return 1
        fi
    fi

    {
        printf '%s\n' "$APPARMOR_BEGIN"
        printf '%s\n' "# Allow qemu to create the NBD sockets used by virtnbdbackup."
        printf '%s\n' "$socket_dir/ rw,"
        printf '%s\n' "$socket_dir/** rwk,"
        printf '%s\n' "$APPARMOR_END"
    } >>"$tmp" || {
        rm -f "$tmp"
        return 1
    }

    if [ -f "$APPARMOR_LOCAL" ]; then
        cat "$tmp" >"$APPARMOR_LOCAL" || {
            rm -f "$tmp"
            echo "ERROR: unable to update $APPARMOR_LOCAL"
            return 1
        }
    else
        cat "$tmp" >"$APPARMOR_LOCAL" || {
            rm -f "$tmp"
            echo "ERROR: unable to create $APPARMOR_LOCAL"
            return 1
        }
        chmod 0644 "$APPARMOR_LOCAL"
    fi
    rm -f "$tmp"
}

# Everything the hypervisor needs before vm_backup.sh can run. Safe to re-run,
# and kept separate from config prompts so config-managed hosts can call
# "setup.sh --prepare" without having their config.sh rewritten.
prepare_system() {
    local socket_dir="${1:-$NBD_SOCKET_DIR_DEFAULT}"
    local state_dir="${2:-$STATE_DIR_DEFAULT}"

    local -a missing=()
    local dep

    echo "Preparing hypervisor for virtnbdbackup"

    for dep in virtnbdbackup curl python3; do
        if ! command -v "$dep" >/dev/null 2>&1; then
            missing+=("$dep")
        fi
    done

    if [ "${#missing[@]}" -gt 0 ]; then
        echo "Installing: ${missing[*]}"
        apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}" || {
            echo "ERROR: failed to install: ${missing[*]}"
            return 1
        }
    fi

    if ! command -v virtnbdbackup >/dev/null 2>&1; then
        echo "ERROR: virtnbdbackup is still not available after install"
        return 1
    fi
    echo "virtnbdbackup present: $(virtnbdbackup -V 2>&1 | head -1)"

    # qemu creates the NBD socket as libvirt-qemu and must be able to unlink a
    # stale one, so the directory is owned by that user rather than root.
    mkdir -p "$socket_dir"
    if id libvirt-qemu >/dev/null 2>&1; then
        chown libvirt-qemu:libvirt-qemu "$socket_dir"
    fi
    chmod 0770 "$socket_dir"
    echo "NBD socket dir: $socket_dir"

    mkdir -p "$state_dir"
    chmod 0700 "$state_dir"
    echo "State dir: $state_dir"

    # The per-domain libvirt AppArmor profiles deny socket creation outside a
    # small set of paths; this override is the supported extension point.
    if [ -d /etc/apparmor.d/abstractions ] && command -v apparmor_parser >/dev/null 2>&1; then
        mkdir -p "$(dirname "$APPARMOR_LOCAL")"
        write_apparmor_override "$socket_dir" || return 1
        echo "Wrote AppArmor override: $APPARMOR_LOCAL"

        local reloaded=0
        for profile in /etc/apparmor.d/libvirt/libvirt-*; do
            case "$profile" in
                *.files) continue ;;
            esac
            [ -f "$profile" ] || continue
            if apparmor_parser -r "$profile" 2>/dev/null; then
                reloaded=$((reloaded + 1))
            fi
        done
        echo "Reloaded $reloaded libvirt AppArmor profiles"
    fi

    return 0
}

if [ "$PREPARE_ONLY" -eq 1 ]; then
    if [ -f "$CONFIG_FILE" ]; then
        # shellcheck disable=SC1091
        . "$CONFIG_FILE"
    fi
    prepare_system "${NBD_SOCKET_DIR:-$NBD_SOCKET_DIR_DEFAULT}" "${STATE_DIR:-$STATE_DIR_DEFAULT}" || exit 1
    chmod +x "$SCRIPT_DIR"/*.sh
    echo "Prepare complete. config.sh was not modified."
    exit 0
fi

prompt() {
    local var_name="$1"
    local label="$2"
    local default_value="$3"
    local secret="${4:-0}"
    local value

    if [ "$secret" = "1" ]; then
        read -r -s -p "$label [$default_value]: " value
        echo
    else
        read -r -p "$label [$default_value]: " value
    fi

    if [ -z "$value" ]; then
        value="$default_value"
    fi

    printf -v "$var_name" '%s' "$value"
}

normalize_ntfy_url() {
    case "$1" in
        http://*|https://*) printf '%s' "$1" ;;
        "") printf '' ;;
        *) printf 'https://ntfy.sh/%s' "$1" ;;
    esac
}

prompt_bool() {
    local var_name="$1"
    local label="$2"
    local default_value="$3"
    local value

    read -r -p "$label [$default_value]: " value
    value=${value:-$default_value}
    printf -v "$var_name" '%s' "$value"
}

echo "vmbackup setup"
echo "Repo path: $SCRIPT_DIR"

prompt LOCAL_BACKUP_PATH "Local backup path" "/local/vm_backups"
prompt RESTORE_IMAGE_DIR "Restore image directory" "/var/lib/libvirt/images"
prompt RESTORE_IMAGE_OWNER "Restored image owner" "libvirt-qemu"
prompt RESTORE_IMAGE_GROUP "Restored image group" "libvirt-qemu"
prompt RESTORE_IMAGE_MODE "Restored image mode" "0640"
prompt LIBVIRT_DEFAULT_URI "Libvirt URI" "qemu:///system"
prompt REMOTE_HOST "Remote backup host (blank stores backups locally)" ""
prompt REMOTE_USER "Remote backup user" "root"
prompt REMOTE_BACKUP_PATH "Remote backup path" "/vm_backups"
prompt RSYNC_SSH_KEY "SSH key for remote transfer" "/root/.ssh/id_rsa_backup"
prompt STATE_DIR "Backup state directory" "$STATE_DIR_DEFAULT"
prompt NBD_SOCKET_DIR "NBD socket directory" "$NBD_SOCKET_DIR_DEFAULT"
prompt RESTORE_WORK_DIR "Restore staging directory" "/var/tmp/vmrestore"
prompt FULL_BACKUP_DAY "Day of week for full backup (0=Sun..6=Sat)" "0"
prompt_bool COMPRESS "Compress backups with lz4? (yes/no)" "yes"
prompt ALERT_EMAIL_FROM "Alert email from (blank disables email)" ""
prompt ALERT_EMAIL_TO "Alert email to (blank disables email)" ""
prompt RESEND_API_KEY "Resend API key" "" 1
prompt NTFY_URL_INPUT "ntfy URL or topic (blank disables ntfy)" ""
NTFY_URL=$(normalize_ntfy_url "$NTFY_URL_INPUT")
prompt FULL_RETENTION_DAYS "Backup chain retention days" "14"
prompt LOGFILE "Backup log file" "/var/log/vm_backup.log"
prompt RESTORE_LOGFILE "Restore log file" "/var/log/vm_restore.log"
prompt RETENTION_LOGFILE "Retention log file" "/var/log/vm_retention.log"
prompt_bool INSTALL_CRON "Install cron jobs? (yes/no)" "yes"
prompt BACKUP_SCHEDULE "Backup schedule" "0 3 * * *"
prompt RETENTION_SCHEDULE "Retention schedule" "15 3 * * *"

mkdir -p "$LOCAL_BACKUP_PATH" "$RESTORE_IMAGE_DIR" /var/lock
touch "$LOGFILE" "$RESTORE_LOGFILE" "$RETENTION_LOGFILE"
chmod 640 "$LOGFILE" "$RESTORE_LOGFILE" "$RETENTION_LOGFILE"

prepare_system "$NBD_SOCKET_DIR" "$STATE_DIR" || exit 1

cat >"$CONFIG_FILE" <<EOF
#!/bin/bash
LOCAL_BACKUP_PATH="$LOCAL_BACKUP_PATH"
RESTORE_IMAGE_DIR="$RESTORE_IMAGE_DIR"
RESTORE_IMAGE_OWNER="$RESTORE_IMAGE_OWNER"
RESTORE_IMAGE_GROUP="$RESTORE_IMAGE_GROUP"
RESTORE_IMAGE_MODE="$RESTORE_IMAGE_MODE"
LIBVIRT_DEFAULT_URI="$LIBVIRT_DEFAULT_URI"
REMOTE_HOST="$REMOTE_HOST"
REMOTE_USER="$REMOTE_USER"
REMOTE_BACKUP_PATH="$REMOTE_BACKUP_PATH"
RSYNC_SSH_KEY="$RSYNC_SSH_KEY"
STATE_DIR="$STATE_DIR"
NBD_SOCKET_DIR="$NBD_SOCKET_DIR"
RESTORE_WORK_DIR="$RESTORE_WORK_DIR"
FULL_BACKUP_DAY="$FULL_BACKUP_DAY"
COMPRESS="$COMPRESS"
ALERT_EMAIL_FROM="$ALERT_EMAIL_FROM"
ALERT_EMAIL_TO="$ALERT_EMAIL_TO"
RESEND_API_KEY="$RESEND_API_KEY"
NTFY_URL="$NTFY_URL"
FULL_RETENTION_DAYS="$FULL_RETENTION_DAYS"
LOGFILE="$LOGFILE"
RESTORE_LOGFILE="$RESTORE_LOGFILE"
RETENTION_LOGFILE="$RETENTION_LOGFILE"
EOF
chmod 600 "$CONFIG_FILE"

chmod +x "$SCRIPT_DIR"/*.sh

if [[ "$INSTALL_CRON" =~ ^([Yy][Ee][Ss]|[Yy])$ ]]; then
    cat >"$CRON_FILE" <<EOF
$BACKUP_SCHEDULE root $SCRIPT_DIR/vm_backup.sh >> $LOGFILE 2>&1
$RETENTION_SCHEDULE root $SCRIPT_DIR/vm_retention.sh >> $RETENTION_LOGFILE 2>&1
EOF
    chmod 644 "$CRON_FILE"
    echo "Wrote cron file: $CRON_FILE"
else
    if [ -f "$CRON_FILE" ]; then
        rm -f "$CRON_FILE" || {
            echo "ERROR: failed to remove existing cron file: $CRON_FILE"
            exit 1
        }
        echo "Removed existing cron file: $CRON_FILE"
    fi
    echo "Skipped cron installation."
fi

echo "Wrote config: $CONFIG_FILE"
if [ -n "$REMOTE_HOST" ]; then
    echo "Backup mode: virtnbdbackup streamed to $REMOTE_USER@$REMOTE_HOST:$REMOTE_BACKUP_PATH"
else
    echo "Backup mode: virtnbdbackup written under $LOCAL_BACKUP_PATH"
fi
echo "Full backups run on day $FULL_BACKUP_DAY, incrementals on other days."
echo "Setup complete. Future updates should only require git pull in $SCRIPT_DIR."
