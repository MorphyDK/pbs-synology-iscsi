[← Back to the README](../README.md)

# Security

## Security notes

- The **CHAP password** is stored in the iSCSI node record under `/etc/iscsi/nodes`, readable by root only. open-iscsi needs it to reconnect on its own. It is never written to the logs, and `iscsiadm` masks it when shown.
- The **alert URL** (an ntfy topic name is effectively a password) is stored in a root-only file (mode 600).
- Use a **dedicated CHAP login** for this target, not one you use anywhere else.
- Allow only this server's initiator IQN on the Synology.
- Read the script before running it. It is plain bash, and it runs as root. Do not pipe it into a shell. See [Review it before you run it](#review-it-before-you-run-it).

## Preview with `--dry-run`

Add `--dry-run` to the installer, `--add-drive`, `--remove-drive`, `--refresh-monitor` or `--uninstall` and it shows what it would do, then stops. Nothing on the server is changed.

```bash
./pbs-post-install.sh --dry-run
./pbs-post-install.sh --remove-drive --dry-run
./pbs-post-install.sh --uninstall --dry-run
```

For the installer you answer the questions as usual. The connection test logs in to the Synology briefly and logs out again, and anything created for it is removed at the end. Then you get the plan as numbered steps built from your answers. A dry run never installs anything. On a fresh server without the iSCSI tools it still works: it skips the connection test, you type the Synology details and say what the LUN is like (new, holds existing backups, or erase), and the plan starts with installing the tools. The plan follows your answers; the real run checks each step as it goes.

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

The plan screen before the installation lists every change. Nothing is touched before you confirm it. **Test on a spare LUN first if you can, and run a real restore before you rely on any backup setup.** What was and was not tested is listed under [Tested, and not yet tested](testing.md#tested-and-not-yet-tested).
