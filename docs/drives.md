[← Back to the README](../README.md)

# Drives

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
