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

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root"
    exit 1
fi

log() {
    echo "[$(date +"%Y-%m-%d %H:%M:%S")] $1" | tee -a "$RETENTION_LOGFILE"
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

delete_matching_backups() {
    local pattern="$1"
    local days="$2"
    local backup_dir

    DELETE_COUNT=0

    if [ -n "$REMOTE_HOST" ]; then
        local remote_base quoted_base quoted_pattern remote_cmd
        remote_base="${REMOTE_BACKUP_PATH:-$LOCAL_BACKUP_PATH}"
        quoted_base=$(shell_quote "$remote_base")
        quoted_pattern=$(shell_quote "$pattern")
        remote_cmd="find $quoted_base -mindepth 2 -maxdepth 2 -type d -name $quoted_pattern -mtime +$days -print"

        while IFS= read -r backup_dir; do
            [ -n "$backup_dir" ] || continue
            if remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" "rm -rf -- $(shell_quote "$backup_dir")"; then
                log "Deleted remote $REMOTE_HOST:$backup_dir"
                DELETE_COUNT=$((DELETE_COUNT + 1))
            else
                log "Failed to delete remote $REMOTE_HOST:$backup_dir"
            fi
        done < <(remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" "$remote_cmd")

        return
    fi

    while IFS= read -r backup_dir; do
        [ -n "$backup_dir" ] || continue
        rm -rf -- "$backup_dir"
        log "Deleted $backup_dir"
        DELETE_COUNT=$((DELETE_COUNT + 1))
    done < <(find "$LOCAL_BACKUP_PATH" -mindepth 2 -maxdepth 2 -type d -name "$pattern" -mtime +"$days" -print)
}

delete_matching_backups "full-*" "${FULL_RETENTION_DAYS:-14}"
full_deleted="$DELETE_COUNT"

log "Retention cleanup complete (full=$full_deleted)"
