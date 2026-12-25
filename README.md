<div align="center">

<img src="images/social-preview.png" alt="Proxmox Backup Server Synology iSCSI post-install" width="100%">

# Proxmox Backup Server · Synology iSCSI Post-Install

**Put your Proxmox Backup Server datastore on a Synology iSCSI LUN, and keep it connected.**

![version](https://img.shields.io/badge/version-1.17.0-2f81f7?style=flat-square)
![pbs](https://img.shields.io/badge/Proxmox%20Backup%20Server-4.x-e57000?style=flat-square)
![debian](https://img.shields.io/badge/Debian-13%20trixie-d70a53?style=flat-square&logo=debian&logoColor=white)
![synology](https://img.shields.io/badge/Synology-iSCSI%20%2B%20CHAP-b5b5b5?style=flat-square)
![license](https://img.shields.io/badge/license-MIT-yellow?style=flat-square)

<img src="images/demo.gif" alt="Demo: the pbs-menu, the Drives menu and the live view with a traffic graph" width="760">

<sub>Demo with simulated data, not a real server.</sub>

[Quick start](#quick-start) · [Features](#features) · [Screenshots](#screenshots) · [Documentation](#documentation) · [Troubleshooting](docs/troubleshooting.md)

</div>

## Why this exists

Putting a Proxmox Backup Server (PBS) datastore on a Synology over iSCSI works well, until it doesn't:

- the iSCSI session drops when the Synology updates or restarts, and the filesystem turns **read-only**;
- the disk is not mounted yet when PBS starts, so backups land on the **system disk** by mistake;
- a wrong CHAP login retries **every minute** and floods the Synology log;
- an existing disk with backups on it gets **formatted by accident**;
- nobody notices a broken connection until the next backup fails.

This script asks its questions first, shows you the plan, and changes nothing until you confirm it. Afterwards it keeps watching the connection and repairs it.

> **Tested by someone else too:** MrPlanB switched the NAS off in the middle of a backup in his [lab test on YouTube](https://www.youtube.com/watch?v=UnG7vLLRobQ) (v1.12.5 and v1.12.6, with a Linux iSCSI target in place of the Synology).

## Quick start

**You need:** Proxmox Backup Server 4.x on Debian 13, a Synology with DSM 7 and SAN Manager, and a wired network between them.

**1. Prepare the Synology:** create a LUN and an iSCSI target with CHAP. The [Synology guide](docs/synology-setup.md) shows how.

**2. Run the script** as root on the Proxmox Backup Server:

```bash
wget https://raw.githubusercontent.com/MorphyDK/pbs-synology-iscsi/main/pbs-post-install.sh
less pbs-post-install.sh      # it runs as root, so read it first
chmod +x pbs-post-install.sh
./pbs-post-install.sh
```

**3. Choose Terminal or Web guide.** Both ask the same questions, which take about two minutes.

Only want to look? `./pbs-post-install.sh --dry-run` shows every step and changes nothing on the server.

> [!WARNING]
> **Never connect the same LUN to two servers at the same time.** The data will be corrupted.

## Features

- **Guided setup** in the terminal or your browser. It finds the targets and LUNs on your Synology for you.
- **Protects existing backups.** It detects a PBS datastore already on the LUN and can re-attach it. Formatting an existing disk needs a typed confirmation.
- **Repairs itself.** A check every minute finds a lost session or a read-only mount and reconnects it.
- **Survives a NAS restart.** The filesystem waits up to 10 minutes for the Synology instead of failing.
- **Shows you the state** on a live login screen, in a menu (`pbs-menu`) and in a browser control panel.
- **Tells you when something breaks**, by push message or email (optional).
- **Offsite copy to Backblaze B2** (optional), so a fire or a dead NAS cannot take every backup.
- **Updates itself with one key**, and puts the old version back if the update fails.

It can also switch to the no-subscription repository and upgrade the server. See [all features](docs/features.md).

## Screenshots

<div align="center">

<img src="images/webguide-demo.gif" alt="Web guide demo: find the Synology, test the CHAP login, choose the filesystem, review the plan and install in four parts" width="760">

<sub>The web guide, from the first question to a finished installation. Recorded with simulated data and sped up.</sub>

<img src="images/panel-demo.gif" alt="Control panel demo: live graphs, Check and repair now, the Drives menu and the offsite copy" width="760">

<sub>The control panel, recorded with simulated data.</sub>

</div>

## Documentation

| Page | What it covers |
|---|---|
| **Set up** | |
| [Prepare the Synology](docs/synology-setup.md) | LUN, target, CHAP, thin or thick |
| [The web guide](docs/web-guide.md) | Installing from your browser |
| [The installer](docs/installer.md) | Every step, ext4 or XFS, and what it changes on your system |
| **Every day** | |
| [Login screen and menu](docs/login-screen.md) | The dashboard and `pbs-menu` |
| [Control panel](docs/control-panel.md) | The live overview in your browser |
| [Drives](docs/drives.md) | Add or remove a drive, or uninstall everything |
| [Offsite copy](docs/offsite-copy.md) | Backblaze B2: setup, costs, cache and alerts |
| [Commands and updates](docs/commands.md) | Every option, `--status`, and updating |
| **Help and safety** | |
| [Troubleshooting and FAQ](docs/troubleshooting.md) | Common errors, logs and questions |
| [Security](docs/security.md) | Passwords, `--dry-run`, and how to review the script |
| [What has been tested](docs/testing.md) | And what has not been tested yet |

## Good to know

- The script runs as **root** and can format a disk. Read it and the plan before you confirm.
- **Test a restore** before you rely on any backup setup, and keep a second copy of data that matters.
- The offsite copy is new. See [what has been tested](docs/testing.md) before you depend on it.
- Something not working? Start with `pbs-post-install.sh --status`, then [open an issue](https://github.com/MorphyDK/pbs-synology-iscsi/issues).

## Credits and license

Written by **MorphyDK**, with the help of Claude. Thanks to:

- **Derek Seaman**, whose [manual guide](https://www.derekseaman.com/2025/08/how-to-synology-iscsi-lun-for-proxmox-backup-server-datastore.html) inspired it
- **community-scripts**, for the method behind the optional subscription popup removal (MIT)
- **MrPlanB**, for testing it in a lab. His two main findings were fixed in v1.12.7

Released under the [MIT License](LICENSE). Use it at your own risk. Found a security problem? See [SECURITY.md](SECURITY.md).

<sub>An independent community project, not affiliated with or endorsed by Proxmox Server Solutions GmbH or Synology Inc. Proxmox, Proxmox Backup Server and Synology are trademarks of their respective owners.</sub>

<div align="center">

**If this saved you a weekend of debugging, a ⭐ on the repo is very welcome.**

</div>
