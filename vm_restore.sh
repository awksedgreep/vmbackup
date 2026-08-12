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
RESTORE_WORK_DIR="${RESTORE_WORK_DIR:-/var/tmp/vmrestore}"

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root"
    exit 1
fi

log() {
    echo "[$(date +"%Y-%m-%d %H:%M:%S")] $1" | tee -a "$RESTORE_LOGFILE"
}

usage() {
    echo "Usage: $0 [--nolink] [--nostart] [--chain NAME] <VM_NAME> [NEW_VM_NAME]"
    echo "       $0 --list <VM_NAME>"
}

escape_sed() {
    printf '%s' "$1" | sed 's/[\/&]/\\&/g'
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

set_interfaces_link_down() {
    local xml_file="$1"
    local perl_script

    perl_script=$(mktemp)
    cat >"$perl_script" <<'PERL'
s{<interface\b.*?</interface>}{
    my $block = $&;
    $block =~ s{<link\s+state=(["']).*?\1\s*/>}{<link state="down"/>}g;
    if ($block !~ /<link\s+state=/) {
        $block =~ s{(<source\b[^>]*/>)}{$1\n      <link state="down"/>};
    }
    $block;
}gse;
PERL

    perl -0pi "$perl_script" "$xml_file"
    local status=$?
    rm -f "$perl_script"
    return "$status"
}

if [ -n "$REMOTE_HOST" ]; then
    BACKUP_BASE="${REMOTE_BACKUP_PATH:-$LOCAL_BACKUP_PATH}"
else
    BACKUP_BASE="$LOCAL_BACKUP_PATH"
fi

# Run a command against wherever the backups live. stdin is closed because
# these run inside "while read" loops and ssh would otherwise swallow the
# remaining loop input, silently truncating chain and part lists.
target_run() {
    if [ -n "$REMOTE_HOST" ]; then
        remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" "$1" </dev/null
    else
        bash -c "$1" </dev/null
    fi
}

target_fetch() {
    local src="$1" dst="$2"
    if [ -n "$REMOTE_HOST" ]; then
        remote_ssh_cmd "$REMOTE_USER@$REMOTE_HOST" "cat $(shell_quote "$src")" </dev/null >"$dst"
    else
        cp -- "$src" "$dst"
    fi
}

NO_LINK=0
NO_START=0
LIST_ONLY=0
CHAIN_NAME=""

while [ $# -gt 0 ]; do
    case "$1" in
        --nolink) NO_LINK=1; shift ;;
        --nostart) NO_START=1; shift ;;
        --list) LIST_ONLY=1; shift ;;
        --chain) CHAIN_NAME="$2"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        --*) echo "Unknown option: $1"; usage; exit 1 ;;
        *) break ;;
    esac
done

VM_NAME=${1:-""}
NEW_VM_NAME=${2:-$VM_NAME}

if [ -z "$VM_NAME" ]; then
    usage
    exit 1
fi

if ! command -v virtnbdrestore >/dev/null 2>&1; then
    log "ERROR: virtnbdrestore not installed"
    exit 1
fi

VM_BACKUP_DIR="$BACKUP_BASE/$VM_NAME"

CHAINS=$(target_run "find $(shell_quote "$VM_BACKUP_DIR") -mindepth 1 -maxdepth 1 -type d -name 'chain-*' -printf '%T@ %p\n' 2>/dev/null | sort -nr | cut -d' ' -f2-")

if [ -z "$CHAINS" ]; then
    log "No backup chains found for $VM_NAME under $VM_BACKUP_DIR"
    exit 1
fi

if [ "$LIST_ONLY" -eq 1 ]; then
    echo "Backup chains for $VM_NAME (newest first):"
    while IFS= read -r chain; do
        [ -n "$chain" ] || continue
        parts=$(target_run "ls -1 $(shell_quote "$chain") 2>/dev/null | wc -l")
        echo "  $(basename "$chain")  ($parts parts)"
    done <<<"$CHAINS"
    exit 0
fi

if [ -n "$CHAIN_NAME" ]; then
    CHAIN_DIR="$VM_BACKUP_DIR/$CHAIN_NAME"
    if ! target_run "test -d $(shell_quote "$CHAIN_DIR")"; then
        log "Chain not found: $CHAIN_DIR"
        exit 1
    fi
else
    CHAIN_DIR=$(head -1 <<<"$CHAINS")
fi

# full-* sorts before inc-*, and each level's timestamp sorts lexically, so a
# plain sort yields correct chain replay order.
PARTS=$(target_run "ls -1 $(shell_quote "$CHAIN_DIR") 2>/dev/null | grep -E '^(full|inc)-.*\.zip$' | sort")

if [ -z "$PARTS" ]; then
    log "Chain $CHAIN_DIR contains no backup parts"
    exit 1
fi

if ! grep -q '^full-' <<<"$PARTS"; then
    log "Chain $CHAIN_DIR has no full backup, cannot restore"
    exit 1
fi

WORKDIR="$RESTORE_WORK_DIR/$NEW_VM_NAME.$$"
MERGED="$WORKDIR/merged"
RESTORED="$WORKDIR/restored"
mkdir -p "$MERGED" "$RESTORED"

cleanup_workdir() {
    rm -rf -- "$WORKDIR"
}
trap cleanup_workdir EXIT

log "Restoring $VM_NAME from $(basename "$CHAIN_DIR") ($(wc -l <<<"$PARTS") parts) as $NEW_VM_NAME"

while IFS= read -r part; do
    [ -n "$part" ] || continue
    log "Fetching $part"
    if ! target_fetch "$CHAIN_DIR/$part" "$WORKDIR/$part"; then
        log "Failed to fetch $part"
        exit 1
    fi
    if ! python3 -m zipfile -e "$WORKDIR/$part" "$MERGED" >>"$RESTORE_LOGFILE" 2>&1; then
        log "Failed to unpack $part"
        exit 1
    fi
    rm -f -- "$WORKDIR/$part"
done <<<"$PARTS"

log "Replaying chain with virtnbdrestore"
if ! virtnbdrestore -a restore -i "$MERGED" -o "$RESTORED" -n >>"$RESTORE_LOGFILE" 2>&1; then
    log "virtnbdrestore failed, see $RESTORE_LOGFILE"
    exit 1
fi

if [ ! -f "$RESTORED/vmconfig.xml" ]; then
    log "Restore output missing vmconfig.xml"
    exit 1
fi

if virsh -c "$LIBVIRT_DEFAULT_URI" dominfo "$NEW_VM_NAME" >/dev/null 2>&1; then
    read -r -p "VM $NEW_VM_NAME exists. Undefine it? (y/N): " REPLY
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        if virsh -c "$LIBVIRT_DEFAULT_URI" domstate "$NEW_VM_NAME" 2>/dev/null | grep -qi running; then
            virsh -c "$LIBVIRT_DEFAULT_URI" destroy "$NEW_VM_NAME" >>"$RESTORE_LOGFILE" 2>&1 || {
                log "Failed to stop existing VM $NEW_VM_NAME"
                exit 1
            }
        fi
        virsh -c "$LIBVIRT_DEFAULT_URI" undefine "$NEW_VM_NAME" >>"$RESTORE_LOGFILE" 2>&1 || {
            log "Failed to undefine existing VM $NEW_VM_NAME"
            exit 1
        }
    else
        log "Aborted restore"
        exit 1
    fi
fi

TMP_XML=$(mktemp)
cp "$RESTORED/vmconfig.xml" "$TMP_XML"

OLD_VM_NAME=$(sed -n 's:.*<name>\(.*\)</name>.*:\1:p' "$RESTORED/vmconfig.xml" | head -1)
OLD_VM_NAME_ESCAPED=$(escape_sed "$OLD_VM_NAME")
NEW_VM_NAME_ESCAPED=$(escape_sed "$NEW_VM_NAME")

sed -i.bak "0,/<name>${OLD_VM_NAME_ESCAPED}<\/name>/s//<name>${NEW_VM_NAME_ESCAPED}<\/name>/" "$TMP_XML"
sed -i.bak '/<uuid>/d' "$TMP_XML"
sed -i.bak '/<mac address=/d' "$TMP_XML"
rm -f "$TMP_XML.bak"

if [ "$NO_LINK" -eq 1 ]; then
    if ! set_interfaces_link_down "$TMP_XML"; then
        log "Failed to mark restored interfaces link-down"
        rm -f "$TMP_XML"
        exit 1
    fi
    log "Interfaces will be restored with link state down"
fi

# virtnbdrestore names each restored image after the original source
# basename; map those back onto disk targets from the saved domain XML.
DISKMAP=$(python3 - "$RESTORED/vmconfig.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
tree = ET.parse(sys.argv[1])
for disk in tree.getroot().findall("./devices/disk"):
    if disk.get("device") != "disk":
        continue
    src = disk.find("source")
    tgt = disk.find("target")
    if src is None or tgt is None:
        continue
    path = src.get("file") or src.get("dev") or ""
    dev = tgt.get("dev") or ""
    if path and dev:
        print(f"{dev}|{path}")
PY
)

if [ -z "$DISKMAP" ]; then
    log "No file-backed disks found in restored domain XML"
    rm -f "$TMP_XML"
    exit 1
fi

mkdir -p "$RESTORE_IMAGE_DIR"

while IFS='|' read -r target source_path; do
    [ -n "$target" ] || continue

    source_basename=$(basename "$source_path")
    extension="${source_basename##*.}"
    restored_file="$RESTORED/$source_basename"

    if [ ! -f "$restored_file" ]; then
        log "Restored image missing for disk $target ($source_basename)"
        rm -f "$TMP_XML"
        exit 1
    fi

    if [ "$NEW_VM_NAME" = "$VM_NAME" ]; then
        dest_path="$source_path"
    else
        dest_path="$RESTORE_IMAGE_DIR/${NEW_VM_NAME}-${target}.${extension}"
    fi

    mkdir -p "$(dirname "$dest_path")"

    if ! mv -f -- "$restored_file" "$dest_path"; then
        log "Failed to place disk $target at $dest_path"
        rm -f "$TMP_XML"
        exit 1
    fi
    log "Restored disk $target -> $dest_path"

    src_escaped=$(escape_sed "$source_path")
    dst_escaped=$(escape_sed "$dest_path")
    sed -i.bak "s/${src_escaped}/${dst_escaped}/g" "$TMP_XML"
    rm -f "$TMP_XML.bak"
done <<<"$DISKMAP"

if ! virsh -c "$LIBVIRT_DEFAULT_URI" define "$TMP_XML" >>"$RESTORE_LOGFILE" 2>&1; then
    log "Restore failed while defining $NEW_VM_NAME"
    rm -f "$TMP_XML"
    exit 1
fi

rm -f "$TMP_XML"

if [ "$NO_START" -eq 1 ]; then
    log "Restore defined $NEW_VM_NAME from $VM_NAME backups without starting it"
    exit 0
fi

if virsh -c "$LIBVIRT_DEFAULT_URI" start "$NEW_VM_NAME" >>"$RESTORE_LOGFILE" 2>&1; then
    log "Restore successful for $NEW_VM_NAME from $VM_NAME backups"
else
    log "Restore completed but failed to start $NEW_VM_NAME"
    exit 1
fi
