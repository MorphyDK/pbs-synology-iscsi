[← Back to the README](../README.md)

# Login screen and menu

## What you see at login

```
   ██████╗ ██████╗ ███████╗
   ██╔══██╗██╔══██╗██╔════╝   pbs  192.168.0.73
   ██████╔╝██████╔╝███████╗   Proxmox Backup Server  4.2.8
   ██╔═══╝ ██╔══██╗╚════██║   iSCSI storage on Synology
   ██║     ██████╔╝███████║   ● ALL SYSTEMS HEALTHY
   ╚═╝     ╚═════╝ ╚══════╝   pbs-motd v1.17.0 · by MorphyDK
  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  ╭─ Server
  │ System         Debian GNU/Linux 13 (trixie) · kernel 7.0.14-25-pve
  │ Uptime         2d 4h 12m   load 0.15 0.10 0.03  (4 cores)
  │ Memory         ██░░░░░░░░░░░░░░░░░░░░░░  10%  404MB of 3.9GB
  │ System disk    ████░░░░░░░░░░░░░░░░░░░░  17%  4.8GB of 28GB
  │ Updates        ✔ up to date (checked 5h ago)
  │ Reboot         (shown in red when a newer kernel is installed than the one running)
  │ Installer      ✔ v1.17.0 · newest version (checked 3h ago)
  ╰─

  ╭─ iSCSI storage · /mnt/synology
  │ Synology       192.168.0.8   DS1821-1.default-target.961c91d51d1
  │ Connection     ✔ connected · waits 10 min for the NAS
  │ Mount          ✔ /dev/sdb1 · 50GB · ext4 · read-write
  │ Space          ████████░░░░░░░░░░░░░░░░░░░░░░  27%
  │                36GB free  · 13GB used of 49GB
  │ LUN type       thin · weekly TRIM gives deleted backups back to the Synology
  │ Monitor        ✔ checks every minute, repairs by itself · last check 12s ago
  │ Last 24 hours  ✔ no problems logged
  ╰─

  ╭─ Backups
  │ Datastore      synology-backup  /mnt/synology
  │ PBS services   ✔ running · web UI https://192.168.0.73:8007
  │ Last backup    OK · 6h ago
  │ Last GC        OK · 25h ago
  ╰─

  Press m for the menu · h for help · or wait 5s
```

The dashboard is read when you log in, so the free space and connection state are always current. Right after a reboot it waits up to 25 seconds for the Synology instead of showing a false alarm.

## The login screen

Enabled by default. Choose a login style during setup (you can change it later in `pbs-menu` › Settings):

| Style | What happens at login |
|---|---|
| **Dashboard + menu prompt** (default) | Dashboard, then a 5 second prompt: `m` menu, `h` help, or your shell |
| **Dashboard only** | Dashboard, then your shell right away |
| **Live dashboard** | Dashboard that stays open and refreshes every 3 seconds. `q` (or Esc, Enter) gives you the shell |
| **Off** | Nothing. `pbs-menu` still works |

In the **live dashboard** a key bar at the bottom shows what you can do: `m` menu, `l` monitor log, `c` check and repair, `h` help, `p` the whole dashboard in a pager, `q` shell. When something is waiting, sharp red keys appear: `u` install updates, `i` install the new installer, `r` reboot. On a small terminal (the Proxmox console is 80x25) the panels are split over pages: `n` or `→` next, `b` or `←` back.

| Command | What it does |
|---|---|
| `pbs-motd` | Shows the dashboard |
| `pbs-motd --live` | The live dashboard with the key bar (`q` quits) |
| `pbs-motd --watch` | Plain live view, refreshes every 3 seconds (`q` quits) |
| `pbs-motd --update-installer` | Look for a newer installer and install it (asks first) |
| `pbs-motd --rollback` | Go back to the version before the last update |
| `pbs-menu` | Interactive menu (or press `m` at login) |
| `pbs-help` | The key commands for iSCSI, storage and PBS (or press `h` at login) |

**The menu** (`pbs-menu`, or press `m` at login)

```
   ██████╗ ██████╗ ███████╗   pbs  192.168.0.57
   ██╔══██╗██╔══██╗██╔════╝   Proxmox Backup Server  4.2.8
   ██████╔╝██████╔╝███████╗   ● ALL SYSTEMS HEALTHY
   ╚═╝     ╚═════╝ ╚══════╝   pbs-motd v1.17.0 · by MorphyDK
  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  ▄▄▄  synology-Thick  thick · ext4 · 20GB   ● connected
  █●█  █░░░░░░░░░░░░░░░░░░░░░░░░░░░   1%  20GB free
  ▄▄▄  synology-Thin   thin · xfs · 20GB     ● connected
  █●█  █░░░░░░░░░░░░░░░░░░░░░░░░░░░   2%  20GB free

  WATCH     1 Live view      2 Drives             3 Storage
  CHECK     4 Health check   5 Check & repair     6 Monitor log
  SYSTEM    7 Services       8 System updates [3] 9 Installer [NEW]
  TOOLS     p Control panel  w Web guide          o Offsite copy
  OTHER     0 Help           s Settings           q Back to shell
```

Move with the arrow keys and press Enter, or press the number or letter of an item. The header stays where it is: logos, status pill and the drive cards are redrawn after every action, and everything you open scrolls underneath. On a small terminal (the Proxmox console is 80x25) the header shrinks to one line so the menu still fits. A screen that is longer than the space below the header (for example *Drive details* with several drives, or the health check) is shown **page by page**: space or ↓ for the next page, `b` or ↑ to go back, `q` when done.

| Group | Items |
|---|---|
| **Watch** | 1 Live view · 2 Drives ([submenu](drives.md#drives-add-and-remove)) · 3 Storage & datastore |
| **Check** | 4 Health check (the full `--status`) · 5 Check & repair now · 6 Monitor log |
| **System** | 7 Services (status, restart PBS) · 8 System updates (check, install, reboot advice) · 9 Installer update |
| **Tools** | p Control panel (live overview in your browser, shows a link) · w Web guide (add one more drive in your browser) · o Offsite copy (Backblaze B2: set up, check, copy now, alerts, remove). Ctrl+C closes only the browser tool and brings you back to the menu |
| **Other** | 0 Help · key commands · s Settings (login style, update question, installer check, auto-install, refresh speed) · q Back to the shell |

Badges next to an item: red `[!]` on *Drives* and *Check & repair* when a drive has a problem, on *Storage* when a PBS job failed (open it to see which one), on *Services* when PBS is not running; `[3]` or `[reboot]` on *System updates*; `[NEW]` on *Installer*.

**The status in the header also looks at the PBS jobs.** When the last run of a backup, copy (sync), verify, prune or garbage-collection job failed, the header turns red and the job is listed under *Backups* and in *Storage*; the control panel and `--status` do the same. It clears when the next run is OK. Jobs and datastores that no longer exist do not count, and a failed backup stops counting after 7 days (other jobs: 35 days).

It only runs for **root** in an interactive terminal. `scp`, `rsync` and scripts are never affected. The original `/etc/motd` is saved as `/etc/motd.pbs-orig`. Turn the screen off with `MODE=off` in `/etc/pbs-motd.conf`, or remove it with `--motd-remove`.
