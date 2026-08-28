# vmbackup

Run the backup tooling directly from the git checkout. No script copying is required.

## Workflow

1. Clone the repo where you want it to live on the hypervisor.
2. Run `sudo ./setup.sh`.
3. Answer the prompts for backup paths, restore image directory, remote sync, alerts, and cron.
4. For updates later, `git pull` in the same checkout. Run `sudo ./setup.sh --prepare` to
   install dependencies and system settings without rewriting `config.sh`.

## Backup Model

`vm_backup.sh` drives [`virtnbdbackup`](https://github.com/abbbi/virtnbdbackup), which uses
libvirt checkpoints and QCOW2 dirty bitmaps to produce online, thin-provisioned incremental
backups over NBD.

For each running VM it will:

1. pick a backup level: `full` on `FULL_BACKUP_DAY`, otherwise `inc`
2. run `virtnbdbackup` with `-o -`, streaming a zip archive to stdout
3. pipe that stream over ssh to `REMOTE_HOST`, or write it locally when no remote is set
4. record the chain directory and clear the re-baseline marker on success

Guest filesystems are frozen and thawed via the qemu guest agent when available, so no
external snapshot or `blockcommit` pivot is involved.

### Layout

Backups are grouped into chains. A chain is one full backup plus every incremental that
descends from it:

```
<backup path>/<vm>/chain-<timestamp>/
    full-<timestamp>.zip
    inc-<timestamp>.zip
    inc-<timestamp>.zip
```

A weekly full starts a new chain directory. Because an incremental is worthless without its
parent full, retention only ever deletes whole chains.

### Local state

Per-VM state lives under `STATE_DIR` (default `/var/lib/vmbackup/<vm>`) and holds the libvirt
checkpoint metadata (`checkpoints/`), the chain-tracking file `<vm>.cpt`, and the name of the
current chain. `virtnbdbackup` writes `<vm>.cpt` relative to its working directory when
streaming to stdout, so `vm_backup.sh` runs it from inside that directory. Deleting `STATE_DIR`
forces a fresh full backup on the next run.

### Re-baselining

A `full` is forced when any of these hold, so an unusable chain is never extended:

- no chain has been recorded yet
- the previous run did not finish (a `needs_full` marker survives)
- the VM has no libvirt checkpoints
- today matches `FULL_BACKUP_DAY`

## Requirements

- `virtnbdbackup` (Debian 13+: `apt install virtnbdbackup`)
- libvirt 7.6.0 or newer, which enables incremental backup without domain XML changes
- QCOW2 disks; raw disks cannot carry dirty bitmaps and fall back to full copies
- an AppArmor override permitting qemu to create NBD sockets, written by `setup.sh`

`setup.sh` installs the package, creates `NBD_SOCKET_DIR` owned by `libvirt-qemu`, writes
`/etc/apparmor.d/local/abstractions/libvirt-qemu`, and reloads the per-domain libvirt profiles.

## Scripts

- `setup.sh`: interactive setup for `config.sh`, log files, and cron; `--prepare` does system prep only
- `test_notifications.sh`: sends ntfy and email test notifications using the same alert format as the backup script
- `vm_backup.sh`: chain-aware backup runner; accepts optional VM names to limit the run
- `vm_restore.sh`: reassemble a chain and restore a VM
- `vm_retention.sh`: prune whole `chain-*` directories older than `FULL_RETENTION_DAYS`
- `cleanup.sh`: remove cron, logs, state, checkpoints, AppArmor override, and backups while leaving the repo checkout in place

## Backing up

Back up every running VM (what cron runs):

```bash
sudo ./vm_backup.sh
```

Back up specific VMs only, useful for a first baseline:

```bash
sudo ./vm_backup.sh schr1 schr2
```

## Restore

`vm_restore.sh` fetches every part of a chain, unpacks them in order, and replays them with
`virtnbdrestore` before defining the VM.

List available chains:

```bash
sudo ./vm_restore.sh --list schr1
```

Basic usage:

```bash
sudo ./vm_restore.sh <source-vm> [restored-vm-name]
```

Options:

- `--chain <name>`: restore a specific chain instead of the newest
- `--nolink`: restore NICs with libvirt link state set to down
- `--nostart`: define the restored VM but do not start it
- `--preserve-identity`: retain the saved libvirt UUID and MAC addresses;
  requires both `--nolink` and `--nostart`, and refuses an existing UUID

Examples:

Restore a VM in place using the newest chain:

```bash
sudo ./vm_restore.sh schr1
```

Restore a VM as a clone with interfaces link-down:

```bash
sudo ./vm_restore.sh --nolink schr1 tschr1
```

Safest test-restore flow:

```bash
sudo ./vm_restore.sh --nolink --nostart schr1 tschr1
virsh dumpxml tschr1 | grep -A6 '<interface'
virsh start tschr1
```

Behavior notes:

- if the target VM name already exists, the script prompts before undefining it
- restored clones get a fresh UUID
- `<mac address=...>` entries are removed from the saved XML so libvirt can assign new MAC addresses
- identity-preserving restores retain the saved UUID and MAC addresses for licensed appliances;
  the original VM must be absent and the restored definition must be inspected before any link is enabled
- `--nolink` is intended for test restores where you do not want the guest networking to come up immediately
- `--nostart` is the safest option when you want to inspect the restored VM definition before booting it
- restored disks are normalized to `RESTORE_IMAGE_OWNER`, `RESTORE_IMAGE_GROUP`, and
  `RESTORE_IMAGE_MODE` before the domain is defined
- restores stage data under `RESTORE_WORK_DIR`, which needs room for the chain plus the restored disks

## Notes

- `config.sh` is generated by `setup.sh` and should stay out of git.
- `setup.sh` accepts either a full ntfy URL or a bare topic and normalizes bare topics to `https://ntfy.sh/<topic>`.
- email alerts require explicit `from` and `to` addresses plus a Resend API key
- `ALERT_EMAIL_TO` may be a comma-separated recipient list
- `setup.sh` writes cron entries that point back to this checkout, so `git pull` updates what cron runs.
- when `REMOTE_HOST` is configured, `vm_retention.sh` prunes chains on the remote host under `REMOTE_BACKUP_PATH`; otherwise it prunes under `LOCAL_BACKUP_PATH`
- retention always keeps the newest chain for a VM regardless of age, so a restore target survives even after a VM stops being backed up
- `vm_backup.sh` exits non-zero and alerts if any VM fails, so cron surfaces partial runs
