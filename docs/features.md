[← Back to the README](../README.md)

# All features

## Setup you can follow

- **Terminal or browser, your choice** (new in 1.14.0): start the script and pick *Terminal* or *Web guide*. The web guide asks the same questions in your browser, finds the Synology targets and LUNs for you, shows the plan and installs in four steps with progress. See [The web guide](web-guide.md).
- **A browser control panel for every day after the install** (new in 1.15.0): run `--panel` for a live overview of the server and every drive, with a Drives menu (details, add, CHAP login, remove, update the monitors) and a few buttons that always ask first. See [The control panel](control-panel.md).
- **An offsite backup in Backblaze** (new in 1.16.0): send a copy of your backups to Backblaze B2 every night, or back up straight into the cloud, from the terminal or the control panel. The cache can never fill the server's disk, *Verify now* reads the copy back, and *Remove* cleans up completely. See [Offsite copy](offsite-copy.md).
- **It tells you when a job fails** (new in 1.17.0): the header turns red when the last backup, copy, verify, prune or garbage collection failed, and an offsite copy that fails or stops running can send you a **push message or an email**. See [Alerts](offsite-copy.md#alerts-when-a-copy-fails).
- **Plain shell menus**: arrow keys, Enter, number keys. No whiptail or dialog boxes. Black background, colored text, progress bar, live step checklist.
- **Synology guide** before anything is touched: how to create the LUN and target, **thin vs thick**, CHAP, initiator access, MTU.
- **Pick from a list**: the target IQN is discovered from the Synology. You do not copy and paste IQNs.
- **LUN picker** when a target has several LUNs, and the chosen LUN is re-matched by WWN during the install.
- **ext4 or XFS**, with a recommendation based on the LUN size (XFS from 4 TiB).

## Protects your data

- **Detects what is already on the LUN**: empty, an existing filesystem, or an existing **PBS datastore**. You choose to keep it or format it.
- An existing datastore is **re-attached** (PBS 3.3+), so all backups stay.
- Erasing needs an explicit choice **and** a typed confirmation.
- A **write-protected empty mount directory** (`chattr +i`) so nothing can land on the system disk when the LUN is not mounted.
- `/etc/fstab` is **backed up** before every change.

## Stays up

- **Survives a Synology restart or DSM update**: the iSCSI replacement timeout is raised from 2 to **10 minutes**.
- **PBS starts after the mount** (systemd drop-in, `Wants=` and `After=`, so a dead NAS never blocks the web UI).
- **Health monitor every minute**: session, mount, read-only detection, and a real **write test**. It **repairs by itself** (unmount, logout, login, mount, restart PBS) with a cooldown.
- **CHAP-aware**: a rejected login is logged **once** and retried every 15 minutes, not every minute.
- **Alerts** (optional): push message (ntfy or any webhook) or email, only when the state **changes**.
- **Knows thin from thick**: the LUN reports its type, and the installer, `--status` and the login screen show it. **Weekly TRIM** only where it can help (thin LUN with space reclamation), so pruned backups give space back to the Synology. A thin LUN with reclamation switched off in DSM gets a warning.
- Log rotation for the monitor log.

## Knows what is going on

- **Live login dashboard** (MOTD) with the same look as the installer.
- **Update alert**: when packages can be upgraded, the dashboard shows a sharp red, blinking "N UPDATE(S) AVAILABLE" line. Press `u` at login to install them (it lists the packages first and warns if backups are running). Kernel and core updates are flagged, and a **strong reboot warning** follows.
- **Self-update**: once a day the login screen looks on GitHub for a newer release. If there is one, a sharp red "NEW VERSION" line appears. Press `i` and it downloads, checks, saves the old version, installs and tests the new one, and **puts the old one back by itself if anything fails**. Only the login screen and the script are replaced, never your iSCSI, mount or datastore. See [Updating the installer](commands.md#updating-the-installer).
- **Live dashboard** (optional login style): stays open and refreshes until you press `q`, with a key bar for menu, log, repair, updates and reboot. On a small console it splits into pages.
- **Live traffic graph**: reads and writes per second as a small graph, plus the average latency to the NAS, in the live views.
- **Interactive menu** (`pbs-menu`): the logo and status stay **frozen at the top** while the menus scroll below. **Drive cards** show every LUN with a small drive icon, thin/thick, filesystem, a usage bar and its connection. The items are grouped, with **badges** for what needs attention (updates, new installer, PBS stopped, a drive with a problem).
- **`--status`** health check you can also run from cron (exit codes 0 / 1 / 2).
- **`--fix-login`** to type the CHAP login again for an installed target.
- **Drives menu** (in `pbs-menu` and in the control panel): see the details of every drive, **add another LUN**, change the CHAP login, or **remove a drive** again (datastore, monitor, mount and iSCSI login) in the safe order. See [Drives: add and remove](drives.md#drives-add-and-remove).

## The rest of a post-install

- Switches from the enterprise repository (needs a subscription) to the free **no-subscription** repository, and runs the upgrade.
- Creates the **PBS datastore** (or re-attaches an existing one).
- **Optional, off by default:** removes the **"No valid subscription"** popup, using the "NO NAG" method of the community-scripts post-pbs-install script. You have to tick it in step 2 of the setup.
