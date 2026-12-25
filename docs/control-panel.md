[← Back to the README](../README.md)

# The control panel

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
| **Drives menu...** | Drive details · **Add a drive** (opens the web guide in add mode in a new tab) · **Change the CHAP login** · **Remove a drive** (you type the drive name; the same safe order as in [Drives: add and remove](drives.md#drives-add-and-remove)) · **Update the drive monitors** |

**Uninstall everything** is not offered in the browser on purpose. Use `pbs-menu`, then *Drives*, then *Uninstall everything*, in the shell.

**How it protects you**

- The link contains a secret code. The page only answers to that link and its own address, stops after too many wrong links, after 30 minutes without use, or after three hours.
- It runs **fixed commands only**, never anything typed into the page, and never formats a disk. Formatting belongs to the web guide, and needs `ERASE` typed.
- Remove, restart, TRIM and the others are confirmed again on the server side, and *Remove* needs the drive name typed.
- The **CHAP password** is sent over HTTPS to the program that changes the login, and never written to a log or a file by the panel (it is stored in the iSCSI settings, like at the installation). If the server has no HTTPS certificate, the panel refuses to take a password from another computer.
- *Remove a drive* never erases data on the LUN. In Proxmox VE you still have to remove the storage entry yourself (Datacenter › Storage); the panel does not touch your Proxmox VE host.

<div align="center">

<img src="../images/panel-demo.gif" alt="Control panel demo: live graphs, Check and repair now, the Drives menu and the offsite copy" width="760">

<img src="../images/panel-drives-menu.png" alt="Control panel: the Drives menu with details, add, CHAP login, remove and update the monitors" width="760">

<sub>The recording uses simulated data. The screenshot is from a test server (example names and sizes), not a real backup server.</sub>

</div>
