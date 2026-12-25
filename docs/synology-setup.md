[← Back to the README](../README.md)

# Prepare the Synology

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
