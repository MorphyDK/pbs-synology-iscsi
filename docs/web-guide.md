[← Back to the README](../README.md)

# The web guide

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

<img src="../images/webguide-demo.gif" alt="Web guide demo: find the Synology, test the CHAP login, choose the filesystem, review the plan and install in four parts" width="760">

<img src="../images/webguide-lun.png" alt="Web guide: the LUN that was found, and the filesystem choice" width="760">

<img src="../images/webguide-install.png" alt="Web guide: the installation in four parts, each marked done" width="760">

<sub>The recording uses simulated data and is sped up. The screenshots are from a test server with simulated data (example names and sizes), not a real backup server.</sub>

</div>
