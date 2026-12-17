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
failed=0

if [ ! -d "$base" ]; then
    echo "FAILED base $base is not a directory"
    exit 1
fi

chains_file=$(mktemp) || { echo "FAILED unable to create temporary file"; exit 1; }
old_file=$(mktemp) || { rm -f -- "$chains_file"; echo "FAILED unable to create temporary file"; exit 1; }
trap 'rm -f -- "$chains_file" "$old_file"' EXIT

for vmdir in "$base"/*/; do
    [ -d "$vmdir" ] || continue

    if ! find "$vmdir" -mindepth 1 -maxdepth 1 -type d -name 'chain-*' -printf '%T@ %p\n' >"$chains_file" 2>/dev/null; then
        echo "FAILED scanning $vmdir"
        failed=$((failed + 1))
        continue
    fi
    [ -s "$chains_file" ] || continue

    newest=$(sort -nr "$chains_file" | head -1 | cut -d' ' -f2-)

    if ! find "$vmdir" -mindepth 1 -maxdepth 1 -type d -name 'chain-*' -mtime +"$days" -print >"$old_file" 2>/dev/null; then
        echo "FAILED scanning $vmdir"
        failed=$((failed + 1))
        continue
    fi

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
            failed=$((failed + 1))
            echo "FAILED $chain"
        fi
    done <"$old_file"
done

echo "SUMMARY deleted=$deleted kept_newest=$kept failed=$failed"
[ "$failed" -eq 0 ] || exit 1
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

while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
        SUMMARY*) log "Retention summary (${line#SUMMARY })" ;;
        KEPT-NEWEST*) ;;
        *) log "$line" ;;
    esac
done <<<"$RESULT"

if [ "$STATUS" -ne 0 ]; then
    log "Retention failed with status $STATUS"
    exit 1
fi
