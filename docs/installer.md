[← Back to the README](../README.md)

# The installer

## Requirements

| Item | Needs |
|---|---|
| Server | Proxmox Backup Server **4.x on Debian 13 "trixie"** (developed and tested on PBS 4.2). Older versions are untested, and re-attaching an existing datastore needs PBS 3.3 or newer |
| NAS | Synology with DSM 7 and **SAN Manager** (iSCSI) |
| Network | Wired, same LAN or VLAN as the Synology. A dedicated NIC or VLAN for iSCSI is best |
| Packages | Installed for you: `open-iscsi`, `parted`, `xfsprogs` (and `curl` if you pick push alerts) |

Run it as root in a terminal. A window of 80×30 or larger looks best.

## What the installer does

### Setup (questions only)

| # | Step | What happens |
|---|---|---|
| 1 | Welcome | Shows the server, PBS version and OS |
| 2 | Options | Tick what you want: repository, upgrade, iSCSI, datastore, login screen, and (off by default) popup removal |
| 3 | iSCSI tools | Installs `open-iscsi`, `parted`, `xfsprogs`. Touches no disk |
| 4 | Synology guide | Thin vs thick, target, CHAP, access |
| 5 | Connection | Enter the Synology address, pick the target from a list, enter the CHAP login (tested immediately) |
| 6 | LUN & filesystem | The LUN is inspected read-only. **Keep** the existing data or **format**. Choose ext4 or XFS |
| 7 | Mount, datastore, extras | Mount path, datastore name and path, alerts, login screen style |
| 8 | Review | The complete plan. Start, go back and change something, or quit |

### Installation (runs on its own)

| # | Step | What happens |
|---|---|---|
| 1 | APT repositories | Disables the enterprise repo, adds `pbs-no-subscription` |
| 2 | System upgrade | `apt full-upgrade` |
| 3 | Connect to iSCSI target | Saves the node record with CHAP, boot login and the 10-minute timeout |
| 4 | Prepare disk | New GPT + filesystem, or keep what is there |
| 5 | Mount via `/etc/fstab` | UUID-based line with `_netdev,nofail,x-systemd.device-timeout=30` |
| 6 | Monitoring & boot order | Monitor script + cron, logrotate, systemd drop-ins for PBS, TRIM, alerts |
| 7 | PBS datastore | Creates the datastore, or re-attaches the existing one |
| 8 | Subscription popup | Only if you ticked it: applies the "NO NAG" patch |
| 9 | Login screen | Dashboard, menu and help |
| 10 | Finish | Summary, next steps, optional reboot |

### Existing data on the LUN

The installer opens the LUN **read-only** and tells you what it found:

| Found | What you are offered |
|---|---|
| Empty LUN | Create a GPT partition and a filesystem |
| A filesystem with files | **Keep it** (nothing is touched) or format |
| A filesystem with a **PBS datastore** | Keep it and **re-attach** the datastore: all backups stay |
| Already mounted on this server | Left mounted, only the monitoring and boot order are added |

If you format, the installer shows what would be lost and asks you to type a confirmation.

### ext4 or XFS?

Both are fully supported for PBS datastores. PBS stores backups as many small chunk files.

| | ext4 | XFS |
|---|---|---|
| Good for | The proven Linux default, easy to repair | Big volumes and millions of files |
| Grow later | Yes | Yes (never shrink) |
| Created with | 0% reserved blocks (`-m 0`), so the whole LUN is usable | defaults |
| Recommended | Under 4 TiB | **4 TiB and larger** |

## How it keeps the datastore stable

| Problem | What the script does |
|---|---|
| The Synology restarts or updates | The iSCSI replacement timeout is **600 s** (default 120 s). The filesystem waits instead of seeing I/O errors |
| The session drops | The monitor logs in again, mounts, and restarts PBS |
| The filesystem goes read-only | Detected (`ro` mount option and a failed write). Repaired: unmount, logout, login, mount |
| Dead storage that hangs | Every step has a timeout. A stuck write test keeps the lock, so runs never pile up |
| PBS starts before the mount | systemd drop-in: PBS `Wants=` and `After=` the mount unit. A dead NAS still lets the web UI start |
| Backups landing on the system disk | The empty mount directory is immutable (`chattr +i`) |
| Wrong CHAP login | Logged once. Retried only every 15 minutes. Alert sent. Fix with `--fix-login` |
| The installer overwrites a stored login | Stored logins are detected and reused. Saving an empty login is blocked |
| Old leftover iSCSI records | Listed by the installer and `--status`, and can be removed |
| Repair loops | Cooldown of 5 minutes between automatic repairs |
| Alert spam | Alerts only when the state changes (ok → problem, problem → ok) |
| Space not given back | Weekly `fstrim` on thin LUNs with space reclamation. Thick LUNs are recognised and left alone (nothing to give back). Reclamation switched off in DSM is flagged |

## What it changes on your system

| Path | Purpose |
|---|---|
| `/etc/apt/sources.list.d/` | Enterprise repo disabled (`Enabled: false`), `pbs-no-subscription.sources` added |
| `/etc/iscsi/nodes/…` | iSCSI node record: CHAP login, `node.startup=automatic`, `replacement_timeout=600` (root-only) |
| `/etc/fstab` | One UUID line with `_netdev,nofail,x-systemd.device-timeout=30`. Backup: `/etc/fstab.backup.<date>` |
| `/usr/local/bin/check-iscsi-session-<name>.sh` | The monitor |
| root crontab | `*/1 * * * *` the monitor |
| `/etc/pbs-iscsi-monitor-<name>.conf` | Alert settings, mode 600 |
| `/var/log/iscsi-monitor.log` | Monitor log. Rotated weekly, 8 weeks (`/etc/logrotate.d/pbs-iscsi-monitor`) |
| `/etc/systemd/system/proxmox-backup{,-proxy}.service.d/10-iscsi-<name>.conf` | PBS starts after the mount |
| `/etc/apt/apt.conf.d/no-nag-script` | Subscription popup patch, only if you chose it. Re-applied after every update |
| `/usr/local/sbin/pbs-motd` + `/usr/local/bin/pbs-{motd,menu,help}` | Login screen |
| `/etc/profile.d/pbs-motd.sh`, `/etc/pbs-motd.conf`, `/etc/cron.d/pbs-motd` | Login hook, its settings, daily update count and installer check |
| `/var/lib/pbs-motd/` | Update counts, the last installer check, the saved versions for `--rollback` |
| `/var/log/pbs-motd-update.log` | What the installer self-update did |
| `/usr/local/sbin/pbs-post-install.sh` | Copy of this script |
| `/var/log/pbs-post-install.log` | Installer log (mode 600) |
| `/var/lib/pbs-post-install/offsite/` | Only if you set up an offsite copy: one small settings file per copy (names, mode, plans; **no key**), and `alerts.settings` (mode 600) if you turned the alerts on |
| `/etc/cron.d/pbs-offsite-check` | Only with offsite alerts on: looks every 15 minutes |
| PBS configuration (`/etc/proxmox-backup/`) | Only for an offsite copy: an S3 endpoint (PBS keeps the key here), the offsite datastore, prune, verify and sync jobs |
| `/var/lib/pbs-s3-cache/<name>` (or the folder you chose) | Only for an offsite copy: the local cache. Deleted again by *Remove* |
