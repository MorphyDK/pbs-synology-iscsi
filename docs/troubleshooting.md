[← Back to the README](../README.md)

# Troubleshooting and FAQ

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
