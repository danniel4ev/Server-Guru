# Server Guru

**Your VPS, looked after by one Bash file.** It sets up a new Ubuntu server, safely changes one that is already running, and shows you what is going on inside it.

![Bash 5](https://img.shields.io/badge/bash-5-4EAA25?logo=gnubash&logoColor=white)
![Ubuntu 22.04, 24.04, 26.04](https://img.shields.io/badge/ubuntu-22.04%20%7C%2024.04%20%7C%2026.04-E95420?logo=ubuntu&logoColor=white)

```text
 box2  Ubuntu 24.04.5 LTS, up 58m                                                                08:04:25 CET
 1 Overview  2 Processes  3 Docker  4 Security  5 Services  6 Logs
─────────────────────────────────────────────────────────────────────────────────────────────────────────────
 CPU   ░░░░░░░░░░░░░░░░░░░░░░░░░░░   1%  ▂▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁            10 cores, load 0.50 0.35 0.23
 MEM   ██░░░░░░░░░░░░░░░░░░░░░░░░░   7%  ▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁           867 MB of 11.7 GB
 SWAP  ░░░░░░░░░░░░░░░░░░░░░░░░░░░   0%                                   0 B of 12.7 GB
 DISK  ████████████░░░░░░░░░░░░░░░  43%                                   44.5 GB of 104 GB on /
 NET   ↓ 0 B/s        ↑ 0 B/s        ▁▁▁▁▇▁▁▁▁▁▁▁▁▁▁▁█▇▁▁▁
 I/O   read 0 B/s         write 7.5 KB/s

 Needs attention
  ● Nothing right now

 Services
  ● ssh  ● ufw  ● fail2ban  ● docker  ● containerd  ● nginx

 1-6 view  s sort  + - refresh 1s  p pause  q quit
```

## Why it exists

Most setup scripts run once, on an empty server, and then leave you on your own. But a server's life is mostly what comes after: moving the SSH port, adding a site, renewing a certificate, finding out why the disk is full. Those changes happen on a machine people already depend on, where one wrong line can lock you out.

Server Guru is for that whole life:

- **Change without fear.** Risky SSH changes undo themselves unless you prove you can still log in.
- **Respect what is there.** It works with the Docker, Nginx and users you already have instead of starting over.
- **Say what is wrong, and how to fix it.** Every problem the audit finds comes with the command that repairs it.
- **Stay simple.** One readable file. No agent to sign up for, no web panel, no extra open port.

## Quick start

You need root access to an Ubuntu 22.04, 24.04 or 26.04 server that runs systemd. Before you begin:

- Check that your provider gives you a **recovery console**, and take a snapshot if you can.
- Have an SSH key on your own computer. To create one:

  ```bash
  ssh-keygen -t ed25519 -f ~/.ssh/vps_ed25519
  cat ~/.ssh/vps_ed25519.pub   # setup asks for this line, never the other file
  ```

Download `server-guru.sh` from this repository, read it if you like, then copy it over and run it:

```bash
scp server-guru.sh root@SERVER_IP:/root/
ssh -t root@SERVER_IP bash /root/server-guru.sh
```

- **New server:** choose **Set up this server**. It walks you through the rest and installs the `guru` command.
- **Server already in use:** run `bash /root/server-guru.sh install`, then start with `sudo guru audit`. The audit only looks; it changes nothing.

From then on:

```bash
sudo guru              # menu
sudo guru dashboard    # live monitor
sudo guru audit        # what is wrong, and the command that fixes it
```

## What it does

| Area | What you get | Commands |
|---|---|---|
| **Setup** | Admin user, SSH, firewall, Fail2Ban, automatic updates, Docker, Nginx and Certbot, with optional swap, tuning, rclone and monitoring. Includes a profile for servers in Iran that uses domestic mirrors. | `guru setup` |
| **Dashboard** | CPU, memory, disk, network, processes, containers, security, services and logs | `guru dashboard` |
| **Audit** | A security and health score, with guided repair | `guru audit`, `guru audit --fix` |
| **Access** | SSH port, hardening and keys; users; firewall; bans | `guru ssh`, `user`, `firewall`, `fail2ban` |
| **Docker** | Install, logs, mirrors, Compose updates, and a check for ports exposed to the internet | `guru docker` |
| **Websites** | Proxy, static and redirect sites, with Let's Encrypt certificates | `guru nginx`, `ssl` |
| **Backups** | Scheduled, verified and restorable, with an optional off-site copy through rclone | `guru backup` |
| **Alerts** | Metrics history, and messages to Telegram, Slack, Discord, ntfy or any webhook | `guru monitor` |
| **System** | Updates, hostname, timezone, package mirror, services, swap, kernel tuning | `guru system`, `service`, `swap`, `tune` |
| **History** | Every recorded file change, and how to reverse it | `guru history`, `undo` |

`guru help` lists everything. A command with a wrong argument prints its full usage.

### What an audit looks like

This is a fresh, untouched server:

```text
  ✖ SSH accepts passwords  guru ssh harden
  ✖ Firewall is off  guru firewall enable
  ✖ 2 security update(s) waiting  guru system upgrade
  ▲ Fail2Ban does not protect SSH  guru fail2ban install
  ▲ No backup from the last week  guru backup create
  ● No database or Docker API listens publicly
  ● Disk / is 40% full
  ...
  Score 60/100   3 failed, 5 warnings, 6 passed
```

### Everyday examples

```bash
# Put an app on port 3000 behind a domain, with HTTPS
sudo guru nginx add app.example.com --proxy 3000 --www
sudo guru ssl issue app.example.com --www --email you@example.com

# Let only the private network reach the database
sudo guru firewall allow 5432/tcp --from 10.0.0.0/8

# Back up every night, and get told when something breaks
sudo guru backup schedule 03:30
sudo guru monitor enable && sudo guru monitor telegram

# See what would change, without changing it
sudo guru --dry-run docker mirror https://docker.arvancloud.ir

# Feed your own scripts
sudo guru --json status
```

## How it protects a running server

- **SSH changes roll back by themselves.** Before it touches the SSH port, policy or allowed users, Server Guru starts a separate 12-minute timer. You log in from a second terminal and type `VERIFIED`, and it looks for that login in the system journal. If you decline, run out of time or lose the connection, the previous SSH and firewall settings return.
- **File changes are tested and recorded.** Nginx, Docker, Fail2Ban and package mirror settings are tested when applied, and put back if rejected. `guru undo` reverses the latest recorded change.
- **Existing setups are kept.** Setup leaves an installed Docker or Nginx alone, offers to keep current SSH users, and asks about every public port before it turns the firewall on.
- **`--dry-run` shows a command's changes first.** Guided setup is the exception: it has no dry run.
- **`--yes` is not a blank cheque.** Destructive actions, such as deleting a user or restoring over live files, also need `--force`.

## Know before you rely on it

- **Do not reboot during an SSH change.** The rollback timer does not survive it. Keep the recovery console within reach.
- **Undo covers configuration files only**, not packages, accounts or firewall rules.
- **Your provider may have its own firewall.** Open a new SSH port there too.
- **Docker can bypass the firewall.** Ports published on `0.0.0.0` skip UFW. Setup makes `127.0.0.1` the default on new Docker installs, and `guru docker exposed` finds the rest.
- **The `docker` group is equivalent to root.** Add people to it accordingly.
- **Container-based VPSes (LXC, OpenVZ)** do not allow swap or kernel changes, so those commands refuse to run.
- **Backups copy files, not live databases.** Put a script in `/etc/server-guru/backup.d/NAME.sh` that writes a dump to `$GURU_DUMP_DIR`, for example `sudo -u postgres pg_dumpall > "$GURU_DUMP_DIR/all.sql"`.
- **Backups contain secrets.** They include `/etc`, with password hashes and private keys. Only root can read them on the server; use an encrypted rclone remote for off-site copies. Off-site copies are never deleted automatically.

## Where things are

| Path | Contents |
|---|---|
| `/usr/local/sbin/guru` | The program |
| `/etc/server-guru/` | Settings, backup paths and hooks |
| `/var/lib/server-guru/` | Backups, change history, metrics, SSH snapshots, setup reports |
| `/var/log/server-guru.log` | Everything it ran, with output |

## How it is tested

Version 2.0.0 was tested on real Ubuntu systems with systemd in disposable Docker containers, taken through a server's life: guided setup in a real terminal, SSH logins through each port change, a reboot, everyday changes and deliberate failures. ShellCheck runs first. The test suite is not part of this repository.

All suites have passed on Ubuntu 22.04, 24.04 and 26.04, on ARM. Not covered yet: x86 machines, issuing a real Let's Encrypt certificate, uploading to real cloud storage, sending to live chat services, real swap and kernel changes, and a full setup with the Iran profile. Reports from real servers are especially welcome there.

## Contributing

Found a problem? Open an issue with your Ubuntu version, the command you ran and the matching lines from `/var/log/server-guru.log`. Remove addresses, domains and tokens first.

For a code change, keep the program in one file, make sure `shellcheck -S warning server-guru.sh` is clean, and say which Ubuntu version you tried it on.

## License

[MIT](LICENSE)
