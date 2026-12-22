<div align="center">

<img src="images/social-preview.png" alt="Proxmox Backup Server Synology iSCSI post-install: CHAP, self-healing mount, live login dashboard, one-key self-update" width="100%">

# Proxmox Backup Server · Synology iSCSI Post-Install

**A guided post-install script for Proxmox Backup Server (PBS): a stable datastore on a Synology iSCSI LUN with CHAP, a self-healing connection, and a login screen that shows you the state of everything.**

*Plain shell menus · CHAP · ext4 or XFS · keeps your data · repairs itself · live login dashboard · browser control panel · one-key self-update*

![version](https://img.shields.io/badge/version-1.17.0-2f81f7?style=for-the-badge)
![debian](https://img.shields.io/badge/Debian-13%20trixie-d70a53?style=for-the-badge&logo=debian&logoColor=white)
![pbs](https://img.shields.io/badge/Proxmox%20Backup%20Server-4.x-e57000?style=for-the-badge)
![bash](https://img.shields.io/badge/Bash-5.x-4eaa25?style=for-the-badge&logo=gnubash&logoColor=white)
![synology](https://img.shields.io/badge/Synology-iSCSI%20%2B%20CHAP-b5b5b5?style=for-the-badge)
![license](https://img.shields.io/badge/license-MIT-yellow?style=for-the-badge)

<img src="images/demo.gif" alt="Demo of the pbs-menu: dashboard, Drives submenu" width="760">

<sub>Demo with simulated data (example IP and drive names), not a real server.</sub>

[Why](#why-this-exists) · [Features](#features) · [Quick start](#quick-start) · [Web guide](#the-web-guide) · [Control panel](#the-control-panel) · [Offsite copy](#offsite-copy-backblaze-b2) · [Synology guide](#step-1--prepare-the-synology) · [The installer](#what-the-installer-does) · [Login screen](#the-login-screen) · [Commands](#command-reference) · [Troubleshooting](#troubleshooting) · [FAQ](#faq)

</div>

---

## Why this exists

Putting a Proxmox Backup Server datastore on a Synology over iSCSI works well, until it doesn't. The usual ways it goes wrong:

- the iSCSI session drops when the Synology updates or restarts, and the filesystem turns **read-only**;
- the disk is not mounted yet when PBS starts, so PBS writes backups to the **system disk** by mistake;
- a wrong or missing CHAP login retries **every minute** and floods the Synology log;
- an existing disk with backups on it gets **formatted by accident**;
- nobody notices a broken connection until the next backup fails.

This script walks you through the whole setup with questions first and changes second, and then keeps watching the connection afterwards.

> **Nothing is changed until you confirm the plan.** All questions come first. A final review screen lists everything the installer is about to do. Disks are only erased if you explicitly choose it and type a confirmation.

---

## Features

### Setup you can follow

- **Terminal or browser, your choice** (new in 1.14.0): start the script and pick *Terminal* or *Web guide*. The web guide asks the same questions in your browser, finds the Synology targets and LUNs for you, shows the plan and installs in four steps with progress. See [The web guide](#the-web-guide).
- **A browser control panel for every day after the install** (new in 1.15.0): run `--panel` for a live overview of the server and every drive, with a Drives menu (details, add, CHAP login, remove, update the monitors) and a few buttons that always ask first. See [The control panel](#the-control-panel).
- **An offsite backup in Backblaze** (new in 1.16.0): send a copy of your backups to Backblaze B2 every night, or back up straight into the cloud, from the terminal or the control panel. The cache can never fill the server's disk, *Verify now* reads the copy back, and *Remove* cleans up completely. See [Offsite copy](#offsite-copy-backblaze-b2).
- **It tells you when a job fails** (new in 1.17.0): the header turns red when the last backup, copy, verify, prune or garbage collection failed, and an offsite copy that fails or stops running can send you a **push message or an email**. See [Alerts](#alerts-when-a-copy-fails).
- **Plain shell menus**: arrow keys, Enter, number keys. No whiptail or dialog boxes. Black background, colored text, progress bar, live step checklist.
- **Synology guide** before anything is touched: how to create the LUN and target, **thin vs thick**, CHAP, initiator access, MTU.
- **Pick from a list**: the target IQN is discovered from the Synology. You do not copy and paste IQNs.
- **LUN picker** when a target has several LUNs, and the chosen LUN is re-matched by WWN during the install.
- **ext4 or XFS**, with a recommendation based on the LUN size (XFS from 4 TiB).

### Protects your data

- **Detects what is already on the LUN**: empty, an existing filesystem, or an existing **PBS datastore**. You choose to keep it or format it.
- An existing datastore is **re-attached** (PBS 3.3+), so all backups stay.
- Erasing needs an explicit choice **and** a typed confirmation.
- A **write-protected empty mount directory** (`chattr +i`) so nothing can land on the system disk when the LUN is not mounted.
- `/etc/fstab` is **backed up** before every change.

### Stays up

- **Survives a Synology restart or DSM update**: the iSCSI replacement timeout is raised from 2 to **10 minutes**.
- **PBS starts after the mount** (systemd drop-in, `Wants=` and `After=`, so a dead NAS never blocks the web UI).
- **Health monitor every minute**: session, mount, read-only detection, and a real **write test**. It **repairs by itself** (unmount, logout, login, mount, restart PBS) with a cooldown.
- **CHAP-aware**: a rejected login is logged **once** and retried every 15 minutes, not every minute.
- **Alerts** (optional): push message (ntfy or any webhook) or email, only when the state **changes**.
- **Knows thin from thick**: the LUN reports its type, and the installer, `--status` and the login screen show it. **Weekly TRIM** only where it can help (thin LUN with space reclamation), so pruned backups give space back to the Synology. A thin LUN with reclamation switched off in DSM gets a warning.
- Log rotation for the monitor log.

### Knows what is going on

- **Live login dashboard** (MOTD) with the same look as the installer.
- **Update alert**: when packages can be upgraded, the dashboard shows a sharp red, blinking "N UPDATE(S) AVAILABLE" line. Press `u` at login to install them (it lists the packages first and warns if backups are running). Kernel and core updates are flagged, and a **strong reboot warning** follows.
- **Self-update**: once a day the login screen looks on GitHub for a newer release. If there is one, a sharp red "NEW VERSION" line appears. Press `i` and it downloads, checks, saves the old version, installs and tests the new one, and **puts the old one back by itself if anything fails**. Only the login screen and the script are replaced, never your iSCSI, mount or datastore. See [Updating the installer](#updating-the-installer).
- **Live dashboard** (optional login style): stays open and refreshes until you press `q`, with a key bar for menu, log, repair, updates and reboot. On a small console it splits into pages.
- **Live traffic graph**: reads and writes per second as a small graph, plus the average latency to the NAS, in the live views.
- **Interactive menu** (`pbs-menu`): the logo and status stay **frozen at the top** while the menus scroll below. **Drive cards** show every LUN with a small drive icon, thin/thick, filesystem, a usage bar and its connection. The items are grouped, with **badges** for what needs attention (updates, new installer, PBS stopped, a drive with a problem).
- **`--status`** health check you can also run from cron (exit codes 0 / 1 / 2).
- **`--fix-login`** to type the CHAP login again for an installed target.
- **Drives menu** (in `pbs-menu` and in the control panel): see the details of every drive, **add another LUN**, change the CHAP login, or **remove a drive** again (datastore, monitor, mount and iSCSI login) in the safe order. See [Drives: add and remove](#drives-add-and-remove).

### The rest of a post-install

- Switches from the enterprise repository (needs a subscription) to the free **no-subscription** repository, and runs the upgrade.
- Creates the **PBS datastore** (or re-attaches an existing one).
- **Optional, off by default:** removes the **"No valid subscription"** popup, using the "NO NAG" method of the community-scripts post-pbs-install script. You have to tick it in step 2 of the setup.

---

## What you see at login

```
   ██████╗ ██████╗ ███████╗
   ██╔══██╗██╔══██╗██╔════╝   pbs  192.168.0.73
   ██████╔╝██████╔╝███████╗   Proxmox Backup Server  4.2.8
   ██╔═══╝ ██╔══██╗╚════██║   iSCSI storage on Synology
   ██║     ██████╔╝███████║   ● ALL SYSTEMS HEALTHY
   ╚═╝     ╚═════╝ ╚══════╝   pbs-motd v1.13.0 · by MorphyDK
  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  ╭─ Server
  │ System         Debian GNU/Linux 13 (trixie) · kernel 7.0.14-25-pve
  │ Uptime         2d 4h 12m   load 0.15 0.10 0.03  (4 cores)
  │ Memory         ██░░░░░░░░░░░░░░░░░░░░░░  10%  404MB of 3.9GB
  │ System disk    ████░░░░░░░░░░░░░░░░░░░░  17%  4.8GB of 28GB
  │ Updates        ✔ up to date (checked 5h ago)
  │ Reboot         (shown in red when a newer kernel is installed than the one running)
  │ Installer      ✔ v1.13.0 · newest version (checked 3h ago)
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

---

## Quick start

> Run it as **root**, in a terminal, on the Proxmox Backup Server. A window of 80×30 or larger looks best.

```bash
# 1. get the script
wget https://raw.githubusercontent.com/MorphyDK/pbs-synology-iscsi/main/pbs-post-install.sh

# 2. read it first. You are about to run a root script, so that is only sensible.
less pbs-post-install.sh

# 3. run it
chmod +x pbs-post-install.sh
./pbs-post-install.sh
```

The script first asks how you want to set up: **Terminal** (the questions in this window, works everywhere, also over SSH) or **Web guide** (the same questions in your browser, see [The web guide](#the-web-guide)). The questions take about two minutes. After the review screen the installer runs on its own.

**Requirements**

| Item | Needs |
|---|---|
| Server | Proxmox Backup Server **4.x on Debian 13 "trixie"** (developed and tested on PBS 4.2). Older versions are untested, and re-attaching an existing datastore needs PBS 3.3 or newer |
| NAS | Synology with DSM 7 and **SAN Manager** (iSCSI) |
| Network | Wired, same LAN or VLAN as the Synology. A dedicated NIC or VLAN for iSCSI is best |
| Packages | Installed for you: `open-iscsi`, `parted`, `xfsprogs` (and `curl` if you pick push alerts) |

---

## Step 1 · Prepare the Synology

The installer shows this guide on screen too, but doing it first saves time.

**1. Create the LUN** (DSM › SAN Manager › LUN › Create)

| Setting | Recommendation |
|---|---|
| Name | e.g. `PBS-Backup` |
| Location | The volume that should hold the backups |
| Capacity | PBS deduplicates, but plan room for many versions |
| Allocation | **Thin** or **Thick**, see below |

| | Thin provisioning | Thick provisioning |
|---|---|---|
| Space on the NAS | Only what is actually written | Full size reserved immediately |
| Performance | A little slower | Best and most consistent |
| Space reclamation | **Yes**, pruned backups free space on the NAS (the installer enables weekly TRIM) | No |
| Risk | The NAS volume can fill up if over-committed | Backups can never fail because the NAS is full |
| Choose it when | The volume is shared with other data | The volume is dedicated to backups |

**2. Create the iSCSI target** and map the LUN to it. Turn on **CHAP** and set a username and password (Synology wants 12–16 characters).

**3. Allow only this PBS server.** Give this server's initiator IQN access to the target (the installer shows the IQN after it installs the iSCSI tools). Keep **Allow multiple sessions** disabled.

> ⚠️ **Never connect the same LUN to two servers at the same time.** ext4 and XFS are not cluster filesystems. The data **will** be corrupted.

**Network tips:** use a wired link, and the same MTU on both sides (jumbo frames on both, or on neither).

---

## The web guide

Choose *Web guide* at the start, or run `./pbs-post-install.sh --web`. The script prints a link like `https://<server-ip>:8443/<secret>/`. Open it in a browser on your own computer. The browser warns about the certificate, because it is this server's own PBS certificate; the connection is encrypted.

What it does:

- asks the same questions as the terminal, **finds the targets and LUNs** on your Synology for you (it logs in for a moment, read-only, and logs out again) and tells you whether the LUN is thin or thick;
- shows the plan, and changes nothing until you press **Start the installation**;
- installs in **four parts with a button between them**: 1 prepare the server (repository, upgrade, iSCSI tools, cron), 2 connect to the Synology (CHAP login, check that it is the same LUN you looked at), 3 prepare the disk and mount it (formatting an existing disk needs you to type `ERASE`), 4 monitor and boot order, datastore, login screen.

It uses the same checks and the same steps as the terminal installer, so both follow the same rules and refuse the same unsafe things.

How it protects you:

- The link contains a secret code. The page only answers to that link, to its own address, and only over HTTPS. It stops after too many wrong links, after 30 minutes without use, or after three hours.
- The **CHAP password** is typed on the page, sent over the encrypted connection straight to the installer when part 2 starts, and is never written to disk or to a log.
- The installation **keeps running on the server** if you close the page or the terminal. Start `--web` again to follow it. If a part is interrupted (for example by a power cut), the page says so and you can run it again.
- Every part checks the LUN again before it touches anything (size and WWN), and stops if it looks different from the one you looked at.

To add one more drive later, the guide has an **add mode** (the control panel opens it for you, or `pbs-post-install.sh --web-add`): no repository, upgrade, popup or login-screen questions, a free mount path and datastore name are suggested, and the LUN list marks a LUN that already is a drive on this server in red and a free one in green. The guide's last page has an **Add another drive** button.

If the server has no Python 3, the *Web guide* choice is not offered; use the terminal.

<div align="center">

<img src="images/webguide-synology.png" alt="Web guide: the Synology page with the targets found on the NAS and the CHAP login" width="760">

<img src="images/webguide-lun.png" alt="Web guide: the LUN that was found, and the filesystem choice" width="760">

<img src="images/webguide-install.png" alt="Web guide: the installation in four parts, each marked done" width="760">

<sub>Screenshots from a test server with simulated data (example names and sizes), not a real backup server.</sub>

</div>

---

## The control panel

Run `./pbs-post-install.sh --panel`. Like the web guide it prints a link such as `https://<server-ip>:8443/<secret>/`; open it in a browser on your own computer (your browser warns about the certificate because it is this server's own PBS certificate; the connection is encrypted). The page refreshes every 3 seconds while the tab is visible. It needs Python 3.

**What you see**

- the server: uptime, load, kernel, installer version, memory and system disk;
- the PBS datastores with their space, and the services (`proxmox-backup`, `proxmox-backup-proxy`, `iscsid`, `cron`, `fstrim.timer`);
- one card per iSCSI drive: session, mount (read-write or read-only), thin or thick LUN, the monitor, a space ring, throughput and latency for the last 5 minutes, and the last lines of the monitor log;
- a status pill at the top. A problem (a lost session, a read-only mount, a drive that is not mounted, a missing monitor job, a stopped PBS service) turns it red and pulses, with the reason. A drive that is more than 85% full, or problems in the monitor log from the last 24 hours, show as a warning.

**What you can press.** Every button asks first, and shows a result when it is done.

| Button | What it does |
|---|---|
| **Check and repair now** | Runs the same check the monitor runs every minute. A healthy drive is left alone |
| **TRIM now** | Gives free space back to the Synology (thin LUNs with space reclaim only) |
| **Restart PBS services** | Restarts `proxmox-backup` and `proxmox-backup-proxy`. Warns first, because a running backup is interrupted |
| **Clear the log...** | Saves a copy of the monitor log next to it, then empties it |
| **Drives menu...** | Drive details · **Add a drive** (opens the web guide in add mode in a new tab) · **Change the CHAP login** · **Remove a drive** (you type the drive name; the same safe order as in [Drives: add and remove](#drives-add-and-remove)) · **Update the drive monitors** |

**Uninstall everything** is not offered in the browser on purpose. Use `pbs-menu`, then *Drives*, then *Uninstall everything*, in the shell.

**How it protects you**

- The link contains a secret code. The page only answers to that link and its own address, stops after too many wrong links, after 30 minutes without use, or after three hours.
- It runs **fixed commands only**, never anything typed into the page, and never formats a disk. Formatting belongs to the web guide, and needs `ERASE` typed.
- Remove, restart, TRIM and the others are confirmed again on the server side, and *Remove* needs the drive name typed.
- The **CHAP password** is sent over HTTPS to the program that changes the login, and never written to a log or a file by the panel (it is stored in the iSCSI settings, like at the installation). If the server has no HTTPS certificate, the panel refuses to take a password from another computer.
- *Remove a drive* never erases data on the LUN. In Proxmox VE you still have to remove the storage entry yourself (Datacenter › Storage); the panel does not touch your Proxmox VE host.

<div align="center">

<img src="images/panel-overview.png" alt="Control panel: server, datastores, services and an iSCSI drive card with space ring and graphs" width="760">

<img src="images/panel-drives-menu.png" alt="Control panel: the Drives menu with details, add, CHAP login, remove and update the monitors" width="760">

<sub>Screenshots from a test server (example names and sizes), not a real backup server.</sub>

</div>

---

## Offsite copy (Backblaze B2)

An **offsite backup** is a copy of your backups that lives somewhere else, so a fire, a theft or a dead NAS cannot take both. This script can send it to **Backblaze B2**, a cheap cloud storage, using Proxmox Backup Server's own S3 datastore (officially supported from PBS 4.2). You do not need to know S3: you answer four questions and the script does the rest.

> **New in 1.16.0.** Run by the author on a test Proxmox Backup Server against a real Backblaze bucket, in the terminal and in the control panel (see [Tested](#tested-and-not-yet-tested) for what was and was not run). Try it on a test server with a small bucket first.

### Pick one of two ways

| | **Keep a backup of an existing datastore in the cloud** (recommended) | **Create an offsite datastore in Backblaze** |
|---|---|---|
| Short name | *Copy* | *Direct* |
| What happens | Your backups stay where they are (for example on the Synology). A PBS **sync job** sends a copy to Backblaze, by default every night at 02:00, and only the new data | Proxmox VE backs up **straight into Backblaze**. There is no other copy |
| Good | Backups stay fast and work without internet. You have two copies | One copy to look after. No extra space on your NAS |
| Costs you | Storage in Backblaze for the second copy | Backups and restores run at **internet speed**, and a backup fails when the line is down |
| Proxmox VE | Not touched | You add the datastore as a storage yourself (Datacenter › Storage › Add › Proxmox Backup Server) |

If you are unsure, take the first one.

<div align="center">

<img src="images/offsite-choose-way.png" alt="Terminal: How should the offsite copy work? Keep a backup of an existing datastore in the cloud, or create an offsite datastore in Backblaze" width="760">

<sub>The choice in the terminal. The control panel has the same choice under Advanced. Screenshots are from a test server.</sub>

</div>

### Before you start (in Backblaze, one time)

1. Make a **private bucket** (B2 Cloud Storage › Buckets). The name may only use **small letters (a-z), digits and `-`**, 6 to 50 characters, and must not start with `b2-`. Backblaze itself allows capital letters, PBS does not (the setup tells you at once; a bucket cannot be renamed, so make a new one).
2. In the bucket's *Lifecycle Settings* choose **Keep only the last version** (newer screens: *Keep only the latest version of each object*). Otherwise deleted data stays as hidden versions that still cost money.
3. Make an **Application Key** with *Read and Write* for **this one bucket only**, and tick **Allow List All Bucket Names**. Write down the **keyID**, the **applicationKey** (shown once) and the bucket's **Endpoint** (like `s3.eu-central-003.backblazeb2.com`).

Never paste the key anywhere except into this tool.

### Set it up

- **In the control panel:** the *Offsite copy* card, then *Set up offsite copy...*
- **In the terminal:** start `./pbs-post-install.sh` and choose *Offsite copy (Backblaze B2)*, or run `./pbs-post-install.sh --offsite` (also in `pbs-menu`, key `o`). Add `--dry-run` to see every step and change nothing.

Both ask for the same things and do the same steps:

1. **Which way** (see above). In *Copy* you also choose which datastore to copy.
2. **Bucket, endpoint, keyID, application key.** The script tests the key against the bucket before it creates anything.
3. **A name for the offsite datastore** (default `b2-offsite`, the next free one if that is taken). The name is also the folder prefix in the bucket, so a different name does not see the data of another one; use the **same name** to find old data again.
4. **The cache folder and its largest size** (see the next section). Both are chosen for you if you do nothing.
5. **How long to keep backups** (default 14 daily, 8 weekly, 6 monthly), **when to run garbage collection** (default Saturday 05:00), **how often to verify** (default monthly) and, in *Copy*, **what time the copy runs** (default 02:00).
6. **Confirm.** The terminal shows a plan with every step first (and `--dry-run` shows it without changing anything); the panel shows a summary of what will happen before you press *Set up*. If a step fails, everything that was created is removed again.

<div align="center">

<img src="images/offsite-start-menu.png" alt="Terminal: the installer start menu with Control panel and Offsite copy" width="640">

<img src="images/offsite-terminal-plan.png" alt="Terminal: the plan with the six steps before you confirm" width="760">

<sub>The start menu (choose 4, Offsite copy) and the plan you confirm in the terminal.</sub>

</div>

<div align="center">

<img src="images/offsite-panel-setup.png" alt="Control panel: Set up an offsite copy, with bucket, endpoint, keyID and applicationKey" width="600">

<img src="images/offsite-panel-advanced.png" alt="Control panel: the Advanced part with cache folder and size, copy time, verify and keep numbers" width="600">

<sub>The same setup in the control panel. The yellow warning is because this test server has only 22 GiB free.</sub>

</div>

The script then creates: a PBS S3 endpoint (with the Backblaze quirk `skip-if-none-match-header`), the datastore in the bucket, a prune job, a garbage-collection schedule, a verify job and, in *Copy*, the sync job (it never deletes data in the bucket because it vanished locally). In *Copy* you can start the first copy right away or wait for the schedule.

### The local cache (read this before you choose a disk size)

A PBS S3 datastore keeps a **local cache** of what is in the bucket, on the Proxmox Backup Server's own disk. It is a **greedy cache**: it grows until it has used the space it is allowed, and then removes the oldest data. PBS recommends 64 to 128 GiB for it.

- The script **limits the cache** (`max-cache-size`) so it can never fill the server's disk. Left alone it uses **half of the free space, but between 4 and 128 GiB**. You can type your own number (in GiB) in the terminal and in the panel. It cannot be larger than the free space.
- The folder defaults to `/var/lib/pbs-s3-cache/<name>`, or one you name. It must be empty when you set up, and never lies inside a datastore. If the free space is small, the script shows the numbers and offers another disk; below 16 GiB it refuses.
- The size is chosen when the datastore is created. This tool does not change it afterwards.
- The **Usage** bar in the PBS datastore summary shows the disk that holds the cache, not the size of the bucket.
- A restore right after a backup is usually served from the cache, not from Backblaze. That is fast, but it also means such a restore does not prove that the copy in the bucket is complete. See *Verify now*.

**Rule of thumb for a new PBS VM:** a system disk of **100 to 150 GB** if you want an offsite copy, or a second disk for the cache.

### What it costs

Backblaze B2 (checked December 2026 on Backblaze's own pages): about **6.95 USD per TB per month** (the first 10 GB are free), uploads and API calls are free, and **downloads are free up to 3 times what you store**, then 0.01 USD per GB. A **verify downloads the data it checks**, so how often matters. For 452 GB stored: a monthly check is about 0.45 TB (inside the free amount), a weekly check about 1.8 TB (roughly 4 to 5 USD extra per month), a daily check about 13.6 TB (roughly 120 USD). Restores count towards the free amount too. Monthly is the default; weekly or off can be chosen.

**A copy that is never checked is only a hope.** Run *Verify now* now and then, and restore a small VM from the offsite copy once.

### Every day: the Offsite copy card and the terminal menu

The terminal menu and the panel card do the same things:

<div align="center">

<img src="images/offsite-panel-card.png" alt="Control panel: the Offsite copy card with last copy OK and the buttons Copy now, Verify now, Change settings and Remove" width="760">

<img src="images/offsite-terminal-menu.png" alt="Terminal: the Offsite copy menu with Status, Set up, Copy now, Verify now, Change settings, Remove and Back" width="760">

<sub>The Offsite copy card in the control panel, and the same menu in the terminal.</sub>

</div>

| | What it does |
|---|---|
| **Status** | Whether the copy is healthy, when it last ran, the cache, the prune, verify and garbage-collection plans |
| **Copy now** | Runs the copy job at once and waits for PBS's summary (*Copy* setups only) |
| **Verify now** | PBS **reads every backup in the offsite datastore back from the bucket** and checks it. This downloads data (see the costs) and can take a long time; the script asks first |
| **Change settings** | How long to keep backups (prune), the copy time, garbage collection and the verify plan. The name, the cache folder and the cache size cannot be changed here: to change them, remove the setup and make it again |
| **Alerts** | A message when a copy fails or stops running, see [Alerts](#alerts-when-a-copy-fails) |
| **Remove** | See below |

<div align="center">

<img src="images/offsite-panel-settings.png" alt="Control panel: Change the settings of the offsite copy" width="520">

<img src="images/offsite-panel-verify.png" alt="Control panel: Verify now asks first and explains the download" width="700">

<sub>Change settings, and the question before a Verify now.</sub>

</div>

These use PBS's own words: *Verify* reads the backups back and checks them, *Prune* removes old backups by your keep rules, *Garbage collection* frees the space of data nobody uses any more. If you change these directly in the PBS web interface, this tool's status does not notice.

### Alerts when a copy fails

Choose *Alerts* in the terminal menu or *Alerts...* on the panel card, and pick a **push message** ([ntfy.sh](https://ntfy.sh) or any URL that accepts a plain POST) or **email** (needs a working sendmail / postfix on the server). A test message is sent first, and the settings are only saved when it could be sent.

- The server looks every 15 minutes (`/etc/cron.d/pbs-offsite-check`). It only reads PBS's own task log: it downloads nothing from Backblaze.
- You get a message when a job of the offsite copy fails, when the copy has not run for 2 days, once a day while it stays broken, and when it works again.
- PBS has its own [notifications](https://pbs.proxmox.com/docs/notifications.html) too, for example for failed sync jobs. These alerts add the case where the copy has **stopped running**, and the message that it works again.
- If the whole server is down, it cannot send a message.
- *Remove* on the last offsite copy removes the alerts too.

### Remove cleans up after itself

*Remove* takes the sync job, the verify and prune jobs, the datastore entry and the S3 endpoint off this server, and then **deletes the local cache folder** whatever you named it, and the empty `/var/lib/pbs-s3-cache` folder after it. It **never deletes your backups in the bucket** (they keep costing storage until you delete them in Backblaze, or delete the backups in PBS and let garbage collection run first) and it never touches your local datastore.

<div align="center">

<img src="images/offsite-terminal-remove.png" alt="Terminal: Remove an offsite copy, with the local cache folder and the empty pbs-s3-cache folder deleted" width="760">

<sub>Remove in the terminal: nothing in the bucket or in your own datastore is touched.</sub>

</div>

The cache folder is only left alone when deleting it would be dangerous: a system folder (such as `/`, `/var/lib` or `/mnt`), a disk or mount point, a symbolic link, a folder inside or around a datastore, or a folder another offsite copy uses. The script then says so and tells you what to delete yourself.

### Good to know

- Data lies in the bucket as PBS holds it: **not encrypted** unless your backups are encrypted (client-side encryption in Proxmox VE). This tool does not set up encryption.
- The secret key is handed to `proxmox-backup-manager` once, as a command-line argument, so other users on the server can see it in the process list for a moment. It is never written to a file, a log or a page by this tool; PBS keeps it in its own configuration. Use a key limited to one bucket. The panel only accepts the key over HTTPS (or from the server itself), and passes it on without storing it.
- **PBS older than 4.2:** S3 storage is officially supported from 4.2. The setup shows a note on an older version; it worked on 4.0.11 in our test, but updating PBS first is recommended.
- Do not delete data in the Backblaze web page behind PBS's back. Delete backups in PBS, let garbage collection run, or use *Remove*.
- Your Proxmox VE host is not touched by this tool.

---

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

---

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

---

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
   ╚═╝     ╚═════╝ ╚══════╝   pbs-motd v1.13.0 · by MorphyDK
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
| **Watch** | 1 Live view · 2 Drives ([submenu](#drives-add-and-remove)) · 3 Storage & datastore |
| **Check** | 4 Health check (the full `--status`) · 5 Check & repair now · 6 Monitor log |
| **System** | 7 Services (status, restart PBS) · 8 System updates (check, install, reboot advice) · 9 Installer update |
| **Tools** | p Control panel (live overview in your browser, shows a link) · w Web guide (add one more drive in your browser) · o Offsite copy (Backblaze B2: set up, check, copy now, alerts, remove). Ctrl+C closes only the browser tool and brings you back to the menu |
| **Other** | 0 Help · key commands · s Settings (login style, update question, installer check, auto-install, refresh speed) · q Back to the shell |

Badges next to an item: red `[!]` on *Drives* and *Check & repair* when a drive has a problem, on *Storage* when a PBS job failed (open it to see which one), on *Services* when PBS is not running; `[3]` or `[reboot]` on *System updates*; `[NEW]` on *Installer*.

**The status in the header also looks at the PBS jobs.** When the last run of a backup, copy (sync), verify, prune or garbage-collection job failed, the header turns red and the job is listed under *Backups* and in *Storage*; the control panel and `--status` do the same. It clears when the next run is OK. Jobs and datastores that no longer exist do not count, and a failed backup stops counting after 7 days (other jobs: 35 days).

It only runs for **root** in an interactive terminal. `scp`, `rsync` and scripts are never affected. The original `/etc/motd` is saved as `/etc/motd.pbs-orig`. Turn the screen off with `MODE=off` in `/etc/pbs-motd.conf`, or remove it with `--motd-remove`.

---

## Drives: add and remove

Menu item **2 Drives menu** (or `pbs-menu`, then `2`) opens a small submenu. The control panel has the same menu (without *Uninstall everything*):

| Entry | What it does |
|---|---|
| **Drive details** | Target, login, session details and disks of every drive. Read-only |
| **Add a drive** | Connects one more Synology LUN: its own mount path, datastore and monitor. Only the drive questions are asked (no repository, upgrade or popup). Same as `pbs-post-install.sh --add-drive` |
| **Change the CHAP login** | Type the username/password again. Same as `--fix-login` |
| **Remove a drive** | Takes a drive away again. Same as `pbs-post-install.sh --remove-drive` |
| **Update the drive monitors** | Gives drives that are already set up the monitor script of this version. Only that one file changes. Same as `pbs-post-install.sh --refresh-monitor` |
| **Uninstall everything** | Removes everything this installer set up. Same as `pbs-post-install.sh --uninstall` |

**Add a drive** suggests `/mnt/synology2` and `synology-backup-2` for the second drive. Use **one iSCSI target per LUN** on the Synology if you can: it keeps each drive independent when one has to be repaired.

**Remove a drive** shows exactly what it will do, and only continues when you type the drive name. In this order:

1. Refuses if a backup, verify, garbage-collection or sync task is running on the datastore.
2. Removes the datastore from PBS. **The backup files stay on the LUN.**
3. Stops the monitor (cron job) so it cannot "repair" the drive you are removing.
4. Unmounts the drive. If it is busy, it shows what uses it and offers to stop PBS for a moment.
5. Removes the `/etc/fstab` line (a copy is kept as `/etc/fstab.backup.<date>`), the empty mount directory and the boot-order file.
6. Logs out of the iSCSI target and deletes its saved settings, **unless another drive uses the same target**.

It never erases data on the LUN and never changes anything on the Synology. Afterwards, remove the storage entry in Proxmox VE (Datacenter › Storage) and check your backup jobs. If you want the space back, delete the LUN on the Synology yourself (SAN Manager › LUN). That deletes the backups on it for good.

If something stops the removal halfway (for example a drive that stays busy), it tells you what was already done. The monitor is put back, and you can run *Remove a drive* again.

---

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

---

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

---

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

---

## Security notes

- The **CHAP password** is stored in the iSCSI node record under `/etc/iscsi/nodes`, readable by root only. open-iscsi needs it to reconnect on its own. It is never written to the logs, and `iscsiadm` masks it when shown.
- The **alert URL** (an ntfy topic name is effectively a password) is stored in a root-only file (mode 600).
- Use a **dedicated CHAP login** for this target, not one you use anywhere else.
- Allow only this server's initiator IQN on the Synology.
- Read the script before running it. It is plain bash, and it runs as root. Do not pipe it into a shell. See [Review it before you run it](#review-it-before-you-run-it).

---

## Preview with `--dry-run`

Add `--dry-run` to the installer, `--add-drive`, `--remove-drive`, `--refresh-monitor` or `--uninstall` and it shows what it would do, then stops. Nothing on the server is changed.

```bash
./pbs-post-install.sh --dry-run
./pbs-post-install.sh --remove-drive --dry-run
./pbs-post-install.sh --uninstall --dry-run
```

For the installer you answer the questions as usual. The connection test logs in to the Synology briefly and logs out again, and anything created for it is removed at the end. Then you get the plan as numbered steps built from your answers. A dry run never installs anything. On a fresh server without the iSCSI tools it still works: it skips the connection test, you type the Synology details and say what the LUN is like (new, holds existing backups, or erase), and the plan starts with installing the tools. The plan follows your answers; the real run checks each step as it goes.

---

## Review it before you run it

This is a root script that can partition and format a disk, so please read it first. It is plain bash in one file. **Do not pipe it straight into a shell** (`curl ... | bash`); download it, read it, then run it.

Where the things that change a system are, so you can check them in a few minutes:

| What | Where to look |
|---|---|
| Partitions or formats a disk | Only in the function `step_disk`: `grep -n 'wipefs\|parted -s\|mkfs\.' pbs-post-install.sh`. It only runs when you chose *new* or *format*. Formatting an existing disk needs you to type `ERASE` (`confirm_erase`). *Keep* and *already mounted* never reach those commands |
| The LUN inspection | `probe_lun`: opens the disk **read-only** to look for a filesystem or a PBS datastore |
| Mount and `/etc/fstab` | `step_mount`: backs up `/etc/fstab` first, one line per drive |
| The monitor and its repairs | `write_monitor_script` (the generated script) and `step_monitor` (cron, boot order) |
| Removing a drive | `run_remove_drive`: shows the plan, needs the drive name typed, never erases data |
| Updates from GitHub | `installer_update` in the login screen: downloads over HTTPS, checks size, syntax and version, keeps a copy, rolls back on failure |

The plan screen before the installation lists every change. Nothing is touched before you confirm it. **Test on a spare LUN first if you can, and run a real restore before you rely on any backup setup.** What was and was not tested is listed under [Tested, and not yet tested](#tested-and-not-yet-tested).

---

## Troubleshooting

<details>
<summary><b>The install stops with <code>crontab: command not found</code></b></summary>

A minimal Debian has no cron, and the monitor is a cron job. From v1.12.7 the installer installs cron itself, before it touches any disk. On an older version, run `apt install cron` and start the installer again: it finds the existing filesystem and keeps your data.

</details>

<details>
<summary><b>After a long NAS outage: what to check</b></summary>

If the NAS was off for longer than the 10-minute wait, writes fail and the filesystem goes read-only. The monitor mounts it again by itself once the NAS is back. Afterwards:

1. Check the real state, not one line in the log: `findmnt /mnt/<your-mount>` and `iscsiadm -m session`.
2. A backup that was running can leave a half-written snapshot, and the next verify job then reports it as failed. Remove it with `proxmox-backup-client snapshot forget <snapshot>` (or in the web interface) and verify again.
3. Stop the backup jobs before a long DSM update. 10 minutes is a wait, not a promise.

</details>

<details>
<summary><b><code>apt update</code> fails with <code>401 Unauthorized</code> from <code>enterprise.proxmox.com</code></b></summary>

The enterprise repository needs a paid subscription. The installer switches it off before its first `apt update`. To do it by hand:

```bash
for f in $(grep -rl enterprise.proxmox.com /etc/apt/sources.list.d/); do mv "$f" "$f.disabled"; done
cat > /etc/apt/sources.list.d/pbs-no-subscription.sources <<'EOF'
Types: deb
URIs: http://download.proxmox.com/debian/pbs
Suites: trixie
Components: pbs-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
apt update
```
</details>

<details>
<summary><b>Synology log: <code>failed to login … due to CHAP required but absent</code>, once a minute</b></summary>

The stored CHAP login is missing or empty. Run `pbs-post-install.sh --fix-login`, then `--status`. The monitor now waits 15 minutes between attempts after a rejected login, so a wrong password cannot flood the log.
</details>

<details>
<summary><b>The login screen shows red "not connected" lines</b></summary>

If the server just booted, wait a minute. The dashboard waits up to 25 seconds and shows only a yellow note in the first minutes. If it stays red: `pbs-menu` › **Check & repair now**, then look at `journalctl -b -u iscsid -u open-iscsi`.
</details>

<details>
<summary><b>The mount is read-only</b></summary>

The filesystem hit an I/O error, usually after a long NAS outage. The monitor repairs it automatically within a minute or two. By hand: `pbs-menu` › **Check & repair now**.
</details>

<details>
<summary><b>The installer seems stuck on "Upgrading packages"</b></summary>

The spinner shows minutes:seconds and the last line of output. After 5 minutes of silence it turns yellow. Check `ps aux | grep -E 'apt|dpkg'` and `tail -30 /var/log/pbs-post-install.log`.
</details>

<details>
<summary><b>The status check shows a yellow warning</b></summary>

Read the line with `⚠`. Common ones: free space over 85 %, `fstrim.timer` not running, or a leftover iSCSI record. A normal reconnect after a reboot is **not** counted as a problem.
</details>

<details>
<summary><b>The subscription popup came back after an update</b></summary>

The apt hook re-applies the patch after every package change. If a PBS update changes the web UI code, the pattern may stop matching. Re-run the installer, or: `apt --reinstall install proxmox-widget-toolkit`, then reload the browser with Ctrl+Shift+R.
</details>

<details>
<summary><b>Where are the logs?</b></summary>

| Log | Where |
|---|---|
| Installer | `/var/log/pbs-post-install.log` |
| Monitor | `/var/log/iscsi-monitor.log` |
| iSCSI | `journalctl -u iscsid` |
| PBS | `journalctl -u proxmox-backup-proxy` |
</details>

---

## FAQ

**Does it erase my disk?**
Only if you choose *format* and type the confirmation. *Keep* touches nothing.

**Can I re-run it?**
Yes. It detects a mounted LUN, keeps a stored CHAP login, corrects an outdated `/etc/fstab` line, and re-attaches an existing datastore. To only update the login screen, use `--motd`.

**Does it work with more than one LUN or target?**
Yes. `--status`, the menu and the dashboard handle several installations. A target with several LUNs shows a picker.

**Can I skip parts?**
Yes. Step 2 of the setup lets you untick the repository switch, the upgrade, iSCSI, the datastore and the login screen. The popup removal is off unless you tick it.

**Why not whiptail?**
Plain shell menus are lighter, work over any SSH session, and look the same everywhere.

**Is the popup removal OK?**
It is optional and off by default. It is the community-maintained approach, and it keeps the software working. If PBS is useful to you, please consider a subscription to support its developers.

**Other NAS brands?**
It is written for Synology (the guide, the CHAP limits, the IQN style). Any iSCSI target should work with the same commands, but only Synology is tested.

---

## Undo

```bash
./pbs-post-install.sh --motd-remove                   # login screen

# monitor + boot order (replace <name> with your mount directory name, e.g. synology)
crontab -l | grep -v "# iSCSI monitor for <name>$" | crontab -
rm /usr/local/bin/check-iscsi-session-<name>.sh /etc/pbs-iscsi-monitor-<name>.conf
rm /etc/systemd/system/proxmox-backup{,-proxy}.service.d/10-iscsi-<name>.conf && systemctl daemon-reload

# popup patch
rm /etc/apt/apt.conf.d/no-nag-script && apt --reinstall install proxmox-widget-toolkit

# disk and connection: unmount, remove the fstab line, then
chattr -i /mnt/<name>
iscsiadm -m node -T <target-iqn> -p <portal> --logout
iscsiadm -m node -T <target-iqn> -p <portal> -o delete
```

The easy way for one drive: `pbs-menu` › **2 Drives** › **Remove a drive** (or `pbs-post-install.sh --remove-drive`), see [Drives: add and remove](#drives-add-and-remove). The manual steps above are what it does for you.

**Remove everything:** `pbs-menu` › **2 Drives** › **Uninstall everything**, or `pbs-post-install.sh --uninstall`. It is all or nothing. It clears the screen, shows a red warning and every step it will take, and only starts when you type `UNINSTALL`. It removes the datastores from PBS (never the backup files), the monitors, mounts and fstab lines, the iSCSI logins, the login screen, the popup patch (if you used it) and the installer copy. **Nothing on the Synology is touched**, so your backups stay on the LUN. It does not remove the `open-iscsi` package or your PBS repository setting. Want to see it first? `pbs-post-install.sh --uninstall --dry-run` lists each step and changes nothing. Afterwards, remove the storage entry in Proxmox VE by hand.

The datastore itself is removed in the PBS web UI (Datastore › Remove). That does not delete the backups on the LUN.

---

## Tested, and not yet tested

**Job status and offsite alerts (v1.17.0):** run by the author on a **test** Proxmox Backup Server 4.2.16 (not a server with backups) with a real Backblaze bucket: an offsite copy was made to fail on purpose (its datastore in maintenance mode). The header of `pbs-menu`, the *Storage* page and the control panel turned red and named the job, a push message (ntfy.sh) arrived by itself from the cron check, and the status was fine again after the next good run. **Only simulated so far:** failed backups, verify, prune and garbage-collection jobs, the "has not run for 2 days" warning, the daily reminder, and email alerts.

**Offsite copy (v1.16.0):** run by the author on a **test** Proxmox Backup Server (not a server with backups) against a **real Backblaze B2 bucket** (EU Central, small amounts of data) on PBS 4.2.15, and earlier on 4.0.11. **Run for real, in the terminal and in the control panel:** the setup several times (with a key limited to one bucket, with your own datastore name and cache folder, with the cache size left automatic and typed by hand), a wrong key and a capital letter in the bucket name (in the terminal: a clear message, everything created is removed again), *Copy now* with the PBS summary, garbage collection, *Prune All* and the verify job on the S3 datastore (all OK), *Verify now* (all OK), *Change settings*, downloading `etc.pxar` back out of the bucket, and **direct mode with a real Proxmox VE** (the datastore added as a storage: backups of three containers and restores of a container to new IDs, all OK), and *Remove* in both the terminal and the panel, with the cache folder and the empty `pbs-s3-cache` folder gone afterwards. **Please note:** a restore right after a backup is served from the local cache, so it did not read from Backblaze. **Tested against simulated tools only:** the failure of each setup step with the automatic undo, direct mode failures, a weekly verify or none, refused input, the safety checks before a cache folder is deleted, and that the key never appears in the page, the log, a file or the output. **Not yet run:** a large copy (how long the first full copy takes), restoring a whole VM from an **empty cache** (straight from the bucket), the **scheduled** runs (the nightly copy, prune, garbage collection and the monthly verify have never run by their schedule), what a verify downloads from a bigger copy, what happens when the cache is full or the disk is full, changing the cache size afterwards, two offsite copies side by side on real Backblaze, encryption, and the Backblaze bill (the prices above are read from Backblaze's pages). Try it on a test server with a small bucket first, and test a restore.

**The control panel (v1.15.0):** run by the author on a test server (not a server with backups) against a real Synology with two drives, one thin and one thick LUN: the live overview, *Check and repair now* (it reconnected a dropped session), *TRIM now* on the thin LUN, *Restart PBS services*, *Clear the log*, *Change the CHAP login*, *Update the drive monitors* (on the test server both drives already had the current text), *Remove a drive* (everything was gone afterwards: datastore, fstab line, cron job, monitor files, session), *Add a drive* through the panel and the add mode of the web guide (two drives on one target, ext4 and XFS), adding a drive again after it was removed, and the red alarm when a session is lost. **Run on a real server (16 Dec 2026):** *Update the drive monitors* in the panel on a live Proxmox Backup Server with one Synology drive whose monitor script was v1.13.0: it was replaced with the v1.15.0 one, the old copy was kept as a `.bak-<date>` file, and the drive stayed healthy. **Tested against simulated tools only:** the refusal to take a password when the page is plain HTTP. Please try the panel on a test server first.

**The web guide (v1.14.0):** run by the author on a test server (not a server with backups) against a real Synology: finding targets and LUNs, the CHAP login test, parts 1 to 4 with a new 5 GB thick LUN formatted as ext4, the login dashboard and the health check afterwards, and a reboot (the disk came back by itself). It kept running when the terminal was closed with Ctrl+C. **Tested against simulated tools only:** keeping an existing filesystem or PBS datastore through the guide, XFS, the refusals (a LUN that changed, a missing `ERASE`, a part run twice) and retrying a part that failed halfway. Please try the guide on a test server first.

**Developed and run against:** Proxmox Backup Server 4.2.x on Debian 13 (trixie), a Synology NAS over iSCSI with CHAP, one thin and one thick LUN (ext4), with TRIM and the login dashboard on two drives.

**Run by the author on a real setup:** the full installation on Proxmox Backup Server 4.2 with a Synology NAS, tested and in use. **Run on real hardware (v1.10.x):** the self-update from GitHub (v1.9.1 → v1.9.2 → v1.9.3 → v1.10.0, press `i`), *Remove a drive* and *Add a drive* on a Synology. **`--uninstall` and `--dry-run` (v1.11.0 and later) were tested against simulated tools only** (dry-run, cancel, a full run); please try `--uninstall --dry-run` first on your own server. The rollback after a failed update, a file with the wrong version or a syntax error (refused), no network, auto-install and `--rollback` were tested against a simulated GitHub only. *Remove a drive* was also run against simulated tools for the edge cases: a running task (refused), PBS refusing the datastore removal, a busy drive, and two drives on one target.

**`--refresh-monitor` (v1.13.0):** run by the author on a real server with one Synology drive whose monitor script came from v1.10.0: the dry run, then the real run. The script was replaced, the old copy was kept, the cron line and the mount were unchanged, and `--status` stayed healthy. The edge cases were tested against simulated tools only, with real v1.12.6 monitor scripts: cancel, a second run (nothing to do), two drives at once, alert settings stored outside the script (untouched), and refusal of a script with a tampered line. Run `--refresh-monitor --dry-run` first on your own server. **Not yet verified on real hardware:** what happens through a full DSM update/reboot with a backup running, the automatic repair after a long outage, and XFS on very large LUNs. **Please test restores before you rely on any backup setup**, and open an issue if something behaves differently on your system.

**Independent lab test by someone else:** MrPlanB tested the script in the video ["Proxmox Backup Server Synology NAS over iSCSI (Lab Test): I Pulled the NAS Mid-Backup"](https://www.youtube.com/watch?v=UnG7vLLRobQ) (v1.12.5, then the self-update to v1.12.6) on Proxmox Backup Server 4.2.14 on Debian 13, with a Linux iSCSI target standing in for the Synology. He tried a wrong CHAP password, a NAS reboot during a backup, and the NAS switched off for 4 and for 12 minutes, plus the self-update and its rollback. Real Synology and DSM were not part of his test, and he points out what he would fix first. Two of his findings were fixed in v1.12.7: the installer now installs cron itself, and the monitor log no longer reports a mount or reconnect that did not happen.

`shellcheck` (0.10.0) is clean on v1.15.0 for the installer, the generated login screen (`pbs-motd`) and the generated monitor script, checked by the author on a real server. The generated monitor script is clean from v1.12.6. The monitor script of a drive set up with an older version keeps its old text (two harmless SC2034 notes about unused variables) until you update it. To fix it right away: `pbs-post-install.sh --refresh-monitor` (see [Updating the installer](#updating-the-installer)).

---

## Roadmap

- A control panel that is always on (a fixed address with a password, for example as an app icon on a phone) - an idea, not started. Today the panel starts when you ask for it and closes itself
- Offsite copy: encryption for the copy (client-side or PBS server-side encryption for sync jobs), an upload speed limit, and other S3 providers
- Datastore prune and garbage-collection presets

---

## Credits & license

- Inspired by **Derek Seaman's** guide, [How To: Synology iSCSI LUN for Proxmox Backup Server Datastore](https://www.derekseaman.com/2025/08/how-to-synology-iscsi-lun-for-proxmox-backup-server-datastore.html). If you prefer the manual, step-by-step way, start there.
- The "NO NAG" popup method comes from the **community-scripts** post-pbs-install script (MIT).
- Written by **MorphyDK**, with the help of Claude.
- Thank you to **MrPlanB** for [testing the script in a lab and publishing the results](https://www.youtube.com/watch?v=UnG7vLLRobQ) ("I Pulled the NAS Mid-Backup"). His two main findings are fixed in v1.12.7.

Released under the **MIT License**. Use it at your own risk. Always keep a second copy of data that matters.

*This is an independent community project. It is not affiliated with or endorsed by Proxmox Server Solutions GmbH or Synology Inc. Proxmox, Proxmox Backup Server and Synology are trademarks of their respective owners.*

Found a security problem? See [SECURITY.md](SECURITY.md).

<div align="center">

**If this saved you a weekend of debugging, a ⭐ on the repo is very welcome.**

</div>
