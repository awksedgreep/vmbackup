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
    echo "[$(date +"%Y-%m-%d %H:%M:%S")] $1" >>"$RETENTION_LOGFILE"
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

if [ -n "$REMOTE_HOST" ]; then
    BACKUP_BASE="${REMOTE_BACKUP_PATH:-$LOCAL_BACKUP_PATH}"
else
    BACKUP_BASE="$LOCAL_BACKUP_PATH"
fi

# Backup chains are deleted whole: an incremental is worthless without the
# full it descends from. The newest chain per VM is always kept regardless of
# age, so a restore target still exists for VMs that stopped being backed up.
read -r -d '' RETENTION_SNIPPET <<'RSCRIPT'
base="$1"
days="$2"
deleted=0
kept=0

for vmdir in "$base"/*/; do
    [ -d "$vmdir" ] || continue

    newest=$(find "$vmdir" -mindepth 1 -maxdepth 1 -type d -name 'chain-*' -printf '%T@ %p\n' 2>/dev/null \
        | sort -nr | head -1 | cut -d' ' -f2-)

    while IFS= read -r chain; do
        [ -n "$chain" ] || continue
        if [ "$chain" = "$newest" ]; then
            kept=$((kept + 1))
            echo "KEPT-NEWEST $chain"
            continue
        fi
        if rm -rf -- "$chain"; then
            deleted=$((deleted + 1))
            echo "DELETED $chain"
        else
            echo "FAILED $chain"
        fi
    done < <(find "$vmdir" -mindepth 1 -maxdepth 1 -type d -name 'chain-*' -mtime +"$days" -print 2>/dev/null)
done

echo "SUMMARY deleted=$deleted kept_newest=$kept"
RSCRIPT

DAYS="${FULL_RETENTION_DAYS:-14}"

log "Retention start (base=$BACKUP_BASE days=$DAYS remote=${REMOTE_HOST:-none})"

if [ -n "$REMOTE_HOST" ]; then
    RESULT=$(printf '%s' "$RETENTION_SNIPPET" \
        | remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" "bash -s $(shell_quote "$BACKUP_BASE") $(shell_quote "$DAYS")")
    STATUS=$?
else
    RESULT=$(printf '%s' "$RETENTION_SNIPPET" | bash -s "$BACKUP_BASE" "$DAYS")
    STATUS=$?
fi

if [ "$STATUS" -ne 0 ]; then
    log "Retention failed with status $STATUS"
    exit 1
fi

while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
        SUMMARY*) log "Retention complete (${line#SUMMARY })" ;;
        KEPT-NEWEST*) ;;
        *) log "$line" ;;
    esac
done <<<"$RESULT"
