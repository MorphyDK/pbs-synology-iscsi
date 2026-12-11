Tag: v1.12.7
Title: Installs cron itself, honest monitor log

Notes:
Found in an independent lab test by MrPlanB - thank you.

- The installer installs cron itself, before it touches any disk. A minimal Debian has no cron, and the install stopped at step 6 with `crontab: command not found` after the LUN was already formatted and mounted. Remove a drive and Uninstall also work on a server without cron.
- The monitor no longer logs "Successfully mounted" or "Successfully reconnected" while the NAS is still off. A mount with `nofail` returns success for a missing disk, and a login command's exit code is not proof of a session. It now checks that the disk is really mounted and the session is LOGGED_IN first.
- README: troubleshooting entries for the cron error and for what to check after a long NAS outage.
