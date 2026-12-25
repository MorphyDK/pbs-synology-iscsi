[← Back to the README](../README.md)

# Offsite copy (Backblaze B2)

An **offsite backup** is a copy of your backups that lives somewhere else, so a fire, a theft or a dead NAS cannot take both. This script can send it to **Backblaze B2**, a cheap cloud storage, using Proxmox Backup Server's own S3 datastore (officially supported from PBS 4.2). You do not need to know S3: you answer four questions and the script does the rest.

> **New in 1.16.0.** Run by the author on a test Proxmox Backup Server against a real Backblaze bucket, in the terminal and in the control panel (see [Tested](testing.md#tested-and-not-yet-tested) for what was and was not run). Try it on a test server with a small bucket first.

## Pick one of two ways

| | **Keep a backup of an existing datastore in the cloud** (recommended) | **Create an offsite datastore in Backblaze** |
|---|---|---|
| Short name | *Copy* | *Direct* |
| What happens | Your backups stay where they are (for example on the Synology). A PBS **sync job** sends a copy to Backblaze, by default every night at 02:00, and only the new data | Proxmox VE backs up **straight into Backblaze**. There is no other copy |
| Good | Backups stay fast and work without internet. You have two copies | One copy to look after. No extra space on your NAS |
| Costs you | Storage in Backblaze for the second copy | Backups and restores run at **internet speed**, and a backup fails when the line is down |
| Proxmox VE | Not touched | You add the datastore as a storage yourself (Datacenter › Storage › Add › Proxmox Backup Server) |

If you are unsure, take the first one.

<div align="center">

<img src="../images/offsite-choose-way.png" alt="Terminal: How should the offsite copy work? Keep a backup of an existing datastore in the cloud, or create an offsite datastore in Backblaze" width="760">

<sub>The choice in the terminal. The control panel has the same choice under Advanced. Screenshots are from a test server.</sub>

</div>

## Before you start (in Backblaze, one time)

1. Make a **private bucket** (B2 Cloud Storage › Buckets). The name may only use **small letters (a-z), digits and `-`**, 6 to 50 characters, and must not start with `b2-`. Backblaze itself allows capital letters, PBS does not (the setup tells you at once; a bucket cannot be renamed, so make a new one).
2. In the bucket's *Lifecycle Settings* choose **Keep only the last version** (newer screens: *Keep only the latest version of each object*). Otherwise deleted data stays as hidden versions that still cost money.
3. Make an **Application Key** with *Read and Write* for **this one bucket only**, and tick **Allow List All Bucket Names**. Write down the **keyID**, the **applicationKey** (shown once) and the bucket's **Endpoint** (like `s3.eu-central-003.backblazeb2.com`).

Never paste the key anywhere except into this tool.

## Set it up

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

<img src="../images/offsite-start-menu.png" alt="Terminal: the installer start menu with Control panel and Offsite copy" width="640">

<img src="../images/offsite-terminal-plan.png" alt="Terminal: the plan with the six steps before you confirm" width="760">

<sub>The start menu (choose 4, Offsite copy) and the plan you confirm in the terminal.</sub>

</div>

<div align="center">

<img src="../images/offsite-panel-setup.png" alt="Control panel: Set up an offsite copy, with bucket, endpoint, keyID and applicationKey" width="600">

<img src="../images/offsite-panel-advanced.png" alt="Control panel: the Advanced part with cache folder and size, copy time, verify and keep numbers" width="600">

<sub>The same setup in the control panel. The yellow warning is because this test server has only 22 GiB free.</sub>

</div>

The script then creates: a PBS S3 endpoint (with the Backblaze quirk `skip-if-none-match-header`), the datastore in the bucket, a prune job, a garbage-collection schedule, a verify job and, in *Copy*, the sync job (it never deletes data in the bucket because it vanished locally). In *Copy* you can start the first copy right away or wait for the schedule.

## The local cache (read this before you choose a disk size)

A PBS S3 datastore keeps a **local cache** of what is in the bucket, on the Proxmox Backup Server's own disk. It is a **greedy cache**: it grows until it has used the space it is allowed, and then removes the oldest data. PBS recommends 64 to 128 GiB for it.

- The script **limits the cache** (`max-cache-size`) so it can never fill the server's disk. Left alone it uses **half of the free space, but between 4 and 128 GiB**. You can type your own number (in GiB) in the terminal and in the panel. It cannot be larger than the free space.
- The folder defaults to `/var/lib/pbs-s3-cache/<name>`, or one you name. It must be empty when you set up, and never lies inside a datastore. If the free space is small, the script shows the numbers and offers another disk; below 16 GiB it refuses.
- The size is chosen when the datastore is created. This tool does not change it afterwards.
- The **Usage** bar in the PBS datastore summary shows the disk that holds the cache, not the size of the bucket.
- A restore right after a backup is usually served from the cache, not from Backblaze. That is fast, but it also means such a restore does not prove that the copy in the bucket is complete. See *Verify now*.

**Rule of thumb for a new PBS VM:** a system disk of **100 to 150 GB** if you want an offsite copy, or a second disk for the cache.

## What it costs

Backblaze B2 (checked December 2026 on Backblaze's own pages): about **6.95 USD per TB per month** (the first 10 GB are free), uploads and API calls are free, and **downloads are free up to 3 times what you store**, then 0.01 USD per GB. A **verify downloads the data it checks**, so how often matters. For 452 GB stored: a monthly check is about 0.45 TB (inside the free amount), a weekly check about 1.8 TB (roughly 4 to 5 USD extra per month), a daily check about 13.6 TB (roughly 120 USD). Restores count towards the free amount too. Monthly is the default; weekly or off can be chosen.

**A copy that is never checked is only a hope.** Run *Verify now* now and then, and restore a small VM from the offsite copy once.

## Every day: the Offsite copy card and the terminal menu

The terminal menu and the panel card do the same things:

<div align="center">

<img src="../images/offsite-panel-card.png" alt="Control panel: the Offsite copy card with last copy OK and the buttons Copy now, Verify now, Change settings and Remove" width="760">

<img src="../images/offsite-terminal-menu.png" alt="Terminal: the Offsite copy menu with Status, Set up, Copy now, Verify now, Change settings, Remove and Back" width="760">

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

<img src="../images/offsite-panel-settings.png" alt="Control panel: Change the settings of the offsite copy" width="520">

<img src="../images/offsite-panel-verify.png" alt="Control panel: Verify now asks first and explains the download" width="700">

<sub>Change settings, and the question before a Verify now.</sub>

</div>

These use PBS's own words: *Verify* reads the backups back and checks them, *Prune* removes old backups by your keep rules, *Garbage collection* frees the space of data nobody uses any more. If you change these directly in the PBS web interface, this tool's status does not notice.

## Alerts when a copy fails

Choose *Alerts* in the terminal menu or *Alerts...* on the panel card, and pick a **push message** ([ntfy.sh](https://ntfy.sh) or any URL that accepts a plain POST) or **email** (needs a working sendmail / postfix on the server). A test message is sent first, and the settings are only saved when it could be sent.

- The server looks every 15 minutes (`/etc/cron.d/pbs-offsite-check`). It only reads PBS's own task log: it downloads nothing from Backblaze.
- You get a message when a job of the offsite copy fails, when the copy has not run for 2 days, once a day while it stays broken, and when it works again.
- PBS has its own [notifications](https://pbs.proxmox.com/docs/notifications.html) too, for example for failed sync jobs. These alerts add the case where the copy has **stopped running**, and the message that it works again.
- If the whole server is down, it cannot send a message.
- *Remove* on the last offsite copy removes the alerts too.

## Remove cleans up after itself

*Remove* takes the sync job, the verify and prune jobs, the datastore entry and the S3 endpoint off this server, and then **deletes the local cache folder** whatever you named it, and the empty `/var/lib/pbs-s3-cache` folder after it. It **never deletes your backups in the bucket** (they keep costing storage until you delete them in Backblaze, or delete the backups in PBS and let garbage collection run first) and it never touches your local datastore.

<div align="center">

<img src="../images/offsite-terminal-remove.png" alt="Terminal: Remove an offsite copy, with the local cache folder and the empty pbs-s3-cache folder deleted" width="760">

<sub>Remove in the terminal: nothing in the bucket or in your own datastore is touched.</sub>

</div>

The cache folder is only left alone when deleting it would be dangerous: a system folder (such as `/`, `/var/lib` or `/mnt`), a disk or mount point, a symbolic link, a folder inside or around a datastore, or a folder another offsite copy uses. The script then says so and tells you what to delete yourself.

## Good to know

- Data lies in the bucket as PBS holds it: **not encrypted** unless your backups are encrypted (client-side encryption in Proxmox VE). This tool does not set up encryption.
- The secret key is handed to `proxmox-backup-manager` once, as a command-line argument, so other users on the server can see it in the process list for a moment. It is never written to a file, a log or a page by this tool; PBS keeps it in its own configuration. Use a key limited to one bucket. The panel only accepts the key over HTTPS (or from the server itself), and passes it on without storing it.
- **PBS older than 4.2:** S3 storage is officially supported from 4.2. The setup shows a note on an older version; it worked on 4.0.11 in our test, but updating PBS first is recommended.
- Do not delete data in the Backblaze web page behind PBS's back. Delete backups in PBS, let garbage collection run, or use *Remove*.
- Your Proxmox VE host is not touched by this tool.
