[← Back to the README](../README.md)

# Commands and updates

## Command reference

```text
./pbs-post-install.sh                 interactive installer
./pbs-post-install.sh --web           the browser guide (the same installation, in four steps)
./pbs-post-install.sh --web-add       the browser guide in add mode: connect one more drive
./pbs-post-install.sh --panel         the browser control panel: live overview, Drives menu, safe buttons
./pbs-post-install.sh --offsite       offsite copy of your backups to Backblaze B2 (add --dry-run to just look)
./pbs-post-install.sh --status        health dashboard, changes nothing
./pbs-post-install.sh --fix-login     type the CHAP username/password again
./pbs-post-install.sh --add-drive     connect one more Synology LUN
./pbs-post-install.sh --remove-drive  remove a drive (datastore, monitor, mount, iSCSI login)
./pbs-post-install.sh --refresh-monitor  give existing drives the monitor script of this version (only that file changes)
./pbs-post-install.sh --uninstall     remove everything this script added (backups on the Synology stay)
./pbs-post-install.sh --dry-run       add to the installer, --add-drive, --remove-drive, --refresh-monitor or --uninstall:
                                      show every step first, change nothing
./pbs-post-install.sh --motd          install or update only the login screen
./pbs-post-install.sh --motd-remove   remove the login screen
./pbs-post-install.sh --motd-update   install THIS file as the login screen + script, keep all settings
                                      (downloads nothing; to get a new version: pbs-motd --update-installer)
./pbs-post-install.sh --version
./pbs-post-install.sh --help
```

After the first install a copy lives at `/usr/local/sbin/pbs-post-install.sh`, so `pbs-post-install.sh --status` works from anywhere. **That copy is replaced each time you run a newer file**, so check the version with `--version`.

### `--status`

Checks, per installation: session, stored CHAP login, reconnect wait, mount (read-write?), free space, a **write test**, TRIM, datastore, boot order, the monitor job, the last 24 hours of the monitor log, alerts, and leftover iSCSI records.

| Exit code | Meaning |
|---|---|
| `0` | Healthy (warnings possible) |
| `1` | A problem was found (from v1.17.0 also when the last run of a PBS job failed) |
| `2` | Not installed / not root |

It prints plain text when piped, so it works in cron:

```bash
0 7 * * * root /usr/local/sbin/pbs-post-install.sh --status >/dev/null || echo "PBS storage problem" | mail -s "PBS" you@example.com
```

## Updating the installer

The login screen checks **once a day** whether a newer release of this project exists. That is one small request to `api.github.com` (the newest release tag). Nothing about your server is sent. Turn it off in `pbs-menu` › Settings (or `UPDATE_CHECK=0` in `/etc/pbs-motd.conf`) and it never contacts GitHub.

When a newer version exists:

- the dashboard shows a red **NEW VERSION** line, and at login you can press `i` (also in the live dashboard and in `pbs-menu` › Installer update);
- it shows the versions and asks before it does anything;
- then, in this order: **download** the release file, **check** it (size, bash syntax, and that the version inside matches the release), **save** the installed version in `/var/lib/pbs-motd/backup`, **install**, and **test** the new login screen;
- if any step fails, the saved version is **put back automatically** and that version is not offered again;
- `pbs-motd --rollback` goes back by hand. The last three versions are kept.

Only `/usr/local/sbin/pbs-motd`, `/usr/local/sbin/pbs-post-install.sh` and the login-screen settings are touched. Your iSCSI connection, mount, monitor, datastores and backups are not. Your settings are kept. The run is logged in `/var/log/pbs-motd-update.log`.

**After an update, existing drives keep their old monitor script.** The monitor of a drive is written when the drive is set up, so an update of the installer does not change it. When the new installer has a better monitor text, `pbs-motd --update-installer` tells you so, and one command brings it over:

```bash
pbs-post-install.sh --refresh-monitor --dry-run   # only look: which drives would get a new monitor script
pbs-post-install.sh --refresh-monitor             # do it (or: pbs-menu › 2 Drives › Update the drive monitors)
```

It replaces **only** `/usr/local/bin/check-iscsi-session-<name>.sh`. The datastore (and its prune, garbage-collection and verify jobs), the mount, the fstab line, the cron line, the iSCSI login and everything on the Synology are not touched. For each drive it keeps the old script next to the new one as `check-iscsi-session-<name>.sh.bak-<date>`, checks the new script with `bash -n`, swaps it in in one step, runs the monitor once and shows what it wrote to `/var/log/iscsi-monitor.log` (a healthy drive writes nothing). It asks before it changes anything, and a drive whose script it cannot read safely, or whose alert settings are stored inside the old script, is skipped with a reason. To go back, copy the `.bak` file over the script; cron uses it from the next minute.

**Auto-install** is a separate switch and is **off by default**: with it on, the daily job installs a newer version by itself, with the same checks and rollback. This is a root script on your backup server. Leave it off if you want to read a release before it runs, and install with `i` when you are ready.

The file is downloaded over HTTPS from this repository's release tag. You trust the repository owner, as you do when you run the script the first time.
