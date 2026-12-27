# ePHEM — Deployment Guide

![Odoo](https://img.shields.io/badge/Odoo-18.0-714B67?logo=odoo&logoColor=white)
![Docker](https://img.shields.io/badge/Docker-Compose-2496ED?logo=docker&logoColor=white)
![NGINX](https://img.shields.io/badge/NGINX-reverse--proxy-009639?logo=nginx&logoColor=white)
![Let's Encrypt](https://img.shields.io/badge/SSL-Let's%20Encrypt-003A70?logo=letsencrypt&logoColor=white)

Deploy and develop ePHEM using Docker. The setup script handles everything — just run it and choose your use case.

**Already have git and know your way around?**

```bash
cd ~
git clone https://github.com/borse/ephem_deployment_docker.git ephem-deploy
cd ephem-deploy
bash setup.sh
```

The script asks what you're setting up and walks you through the rest. The rest of this README is reference. (Windows users: run this inside WSL, in the Ubuntu home folder and never on a Windows drive such as `/mnt/c` or `/mnt/d`. See [Windows — Run Inside WSL](#windows--run-inside-wsl).)

---

## Table of Contents

- [Choose Your Setup](#choose-your-setup)
- [Requirements](#requirements)
- [Windows — Run Inside WSL](#windows--run-inside-wsl)
- [Quick Start](#quick-start)
  - [Step 1 — Install Git](#step-1--install-git)
  - [Step 2 — Clone the repo](#step-2--clone-the-repo)
  - [Step 3 — Run setup](#step-3--run-setup)
- [Mode 1 — Server Deploy](#mode-1--server-deploy)
  - [Where the database is](#where-the-database-is)
  - [Configure Your Settings](#configure-your-settings)
  - [Set Up SSL](#set-up-ssl)
  - [A certificate of your own](#a-certificate-of-your-own)
  - [Open ePHEM](#open-ephem)
- [Mode 2 — Demo / Evaluate](#mode-2--demo--evaluate)
- [Mode 3 — Developer](#mode-3--developer)
  - [macOS: Native Developer Setup](#macos-native-developer-setup)
  - [Developer Prerequisites](#developer-prerequisites)
  - [GitHub SSH Key](#github-ssh-key)
  - [Returning Developers](#returning-developers)
  - [What the Script Sets Up](#what-the-script-sets-up)
  - [Open in PyCharm](#open-in-pycharm)
  - [Docker Plugin for PyCharm](#docker-plugin-for-pycharm)
  - [Colored Logs + One-Click Restart in PyCharm](#colored-logs--one-click-restart-in-pycharm)
  - [Development Cycle](#development-cycle)
  - [Switching to a New Remote Branch](#switching-to-a-new-remote-branch)
  - [Multi-Instance Dev — Several Odoo Servers Side by Side](#multi-instance-dev--several-odoo-servers-side-by-side)
  - [Useful Developer Commands](#useful-developer-commands)
  - [Git Workflow](#git-workflow)
- [ePHEM Custom Modules](#ephem-custom-modules)
- [Adding Domains](#adding-domains)
  - [Sites of other servers](#sites-of-other-servers)
- [Duplicating Databases](#duplicating-databases)
- [Updating ePHEM](#updating-ephem)
- [Backups](#backups)
- [Day-to-Day Commands](#day-to-day-commands)
- [Troubleshooting](#troubleshooting)
- [Uninstalling ePHEM](#uninstalling-ephem)
- [File Structure](#file-structure)
- [Security Notes](#security-notes)
- [Need Help?](#need-help)

---

## Choose Your Setup

When you run `bash setup.sh`, the first thing it asks is who you are:

```
What are you setting up?

  1) Server deploy     — Production or staging server
  2) Demo / Evaluate   — Try ePHEM locally (no development)
  3) Developer         — I'm a collaborator; I want to edit addons and use PyCharm
```

Which of the three is offered depends on the machine:

| Machine | 1) Server deploy | 2) Demo / Evaluate | 3) Developer |
|---|---|---|---|
| Linux | yes | yes | yes |
| Windows (WSL) | hidden | yes | yes |
| macOS | hidden | yes | yes: native (recommended) or Docker |

Under WSL and on macOS the first entry is replaced by one line, `Server deploy is available on Linux servers only.`, and the prompt reads `Choose [2-3]`; the other two keep their numbers. `bash setup.sh --force-server-mode` shows the entry on any machine, and a checkout that is already set up as a server keeps it, so running setup again there works as before.

Here's how each mode works:

![Setup flow](docs/setup-flow.svg)

**Modes 1 and 2** use a read-only **deploy key** — a machine-specific key you email to the ePHEM team to get access to the private addons repo. No GitHub account needed.

**Mode 3** uses your **personal SSH key** already on GitHub — you clone with full write access, push branches, and edit addons live in PyCharm.

---

## Requirements

- **A server or computer** running one of:
  - **Linux** (Ubuntu 22.04+ recommended) — works out of the box
  - **Mac** (macOS 12+) — install [Docker Desktop for Mac](https://docs.docker.com/desktop/install/mac-install/) (not needed for the [native developer setup](#macos-native-developer-setup))
  - **Windows 10/11** — see [Windows — Run Inside WSL](#windows--run-inside-wsl) below
- At least **2 GB RAM**
- **SSH access** (for remote servers) or a terminal (for local machines)
- **A domain name** (for production servers with SSL) — pointed at the server's IP via a DNS A record
- **A way out to the internet** (servers): Docker Hub over HTTPS for the images, and GitHub for the ePHEM modules, over SSH on port 22 or on port 443 (setup takes the one that answers). A server with no way to GitHub at all can still run ePHEM: see [ePHEM Custom Modules](#ephem-custom-modules)

> **No domain?** Fine for testing and local use. A server runs on `http://YOUR_IP` behind nginx, or on `http://YOUR_IP:8069` with the direct option (see [Mode 1](#mode-1--server-deploy)); demo and developer installs run on `http://localhost:8069`. You can add a domain later.

---

## Windows — Run Inside WSL

`setup.sh` is a bash script. On Windows, run it inside **WSL** (Windows Subsystem for Linux). Docker Desktop integrates with WSL out of the box — this setup is well-tested on Windows 11 + Ubuntu + Docker Desktop.

Because `setup.sh` runs *inside* WSL, it can't install WSL itself — that one bootstrap happens on the Windows side first. After that, the steps are identical to Linux (install git → clone → `bash setup.sh`), just run inside the Ubuntu terminal.

**One-time WSL setup:**

1. Open **PowerShell as Administrator** and install WSL with Ubuntu:

   ```powershell
   wsl --install -d Ubuntu
   ```

   Reboot if asked, then finish the Ubuntu setup (UNIX username + password) when the Ubuntu window opens.

2. Install [Docker Desktop for Windows](https://docs.docker.com/desktop/install/windows-install/) (or, in an Administrator PowerShell: `winget install -e --id Docker.DockerDesktop`). Then open Docker Desktop → **Settings → Resources → WSL integration** and enable it for your Ubuntu distro. Make sure Docker Desktop is running.

3. Open the **Ubuntu** terminal from the Start menu (not PowerShell) and continue with the [Quick Start](#quick-start) below — install git, clone, and run `bash setup.sh`. `setup.sh` verifies Docker is reachable from WSL and tells you exactly what to fix if not.

**From here on, run every command in this README inside the Ubuntu (WSL) terminal**, not PowerShell or CMD.

> **Where to clone the repo: in the Ubuntu home folder, never on a Windows drive.** Run `cd ~` before `git clone`, so the repo ends up in `/home/<you>/ephem-deploy`. Ubuntu shows the Windows drives as `/mnt/c`, `/mnt/d` and so on, and a terminal opened from File Explorer, from PowerShell or from an editor often starts in one of them. On some of these drives git cannot set file permissions: the download of the ePHEM modules then stops with `chmod ... Operation not permitted`. On the others everything runs much more slowly. `setup.sh` stops when it is started from a Windows drive and prints the commands that move the repo.

**After Windows starts:** Docker Desktop starts the containers about two seconds before Ubuntu shares the project files with it. Odoo (and nginx) then fail on their config file (`docker ps -a` shows `Exited (127)`, the error says "not a directory"), and Docker does not try again, so ePHEM stays down although nothing is broken. `setup.sh` offers a small start-up helper that starts them again each time Docker comes up: `bash scripts/dev-autostart.sh --install` (or `bash manage.sh`, Maintenance, `s`). It needs systemd in WSL (`[boot] systemd=true` in `/etc/wsl.conf`); the script says how to turn it on. Without it, `bash scripts/dev-autostart.sh` starts them once.

**Using PyCharm on Windows with WSL:**

- Open the project from the WSL filesystem: `File → Open` and paste `\\wsl.localhost\Ubuntu\home\<you>\ephem-deploy\addons` (the ePHEM clone is `ePHEM-core/` inside it).
- Optional but recommended: configure a **WSL-based Python interpreter** (PyCharm Professional) or just open the WSL path — Community Edition handles it fine for editing.
- For the Shell Script run config that calls `scripts/dev-logs.sh` (see [Colored Logs + One-Click Restart in PyCharm](#colored-logs--one-click-restart-in-pycharm)), point **Script path** at the WSL form, e.g.:

  ```
  \\wsl.localhost\Ubuntu\home\<you>\ephem-deploy\scripts\dev-logs.sh
  ```

  PyCharm executes it through WSL automatically because it lives on the WSL filesystem. The same applies for per-instance configs (`dev-logs.sh a`, `dev-logs.sh b`, …).

> **Editing files from Windows:** any editor (PyCharm, VS Code, Notepad++) can edit the WSL files via `\\wsl.localhost\Ubuntu\...`. Avoid copying the folder to `C:\` and editing there — keep one canonical copy under WSL.

---

## Quick Start

The whole process is three steps, the same on every platform:

**1. Install git → 2. Clone the repo → 3. Run `bash setup.sh` → follow the prompts.**

`setup.sh` does everything else — it checks and installs Docker, downloads images, clones the ePHEM addons, and starts the containers.

> **Windows:** do the [one-time WSL setup](#windows--run-inside-wsl) first, then run these three steps **inside the Ubuntu (WSL) terminal**.

### Step 1 — Install Git

- **Linux (Ubuntu/Debian):** `sudo apt update && sudo apt install -y git`
- **Mac:** `xcode-select --install` (Apple's command-line tools include git), or `brew install git`
- **Windows (WSL):** in the Ubuntu terminal — `sudo apt update && sudo apt install -y git`

> Git comes first because you need it to clone the repo that contains `setup.sh` — the script can't install git for that first clone.

### Step 2 — Clone the repo

```bash
cd ~
git clone https://github.com/borse/ephem_deployment_docker.git ephem-deploy
cd ephem-deploy
```

On Windows, `cd ~` is the Ubuntu home folder. Never clone onto a Windows drive (`/mnt/c`, `/mnt/d`, ...): see [Where to clone the repo](#windows--run-inside-wsl).

### Step 3 — Run setup

```bash
bash setup.sh
```

The script asks which mode you want (**Server / Demo / Developer**), then handles the rest: it checks or installs Docker, creates config files, downloads images, clones addons, and starts the containers. Just follow the prompts.

> **First run:** downloads ~1 GB of Docker images (2–5 minutes). Future runs are quick.

---

## Mode 1 — Server Deploy

For deploying ePHEM on a production or staging server. Offered on Linux only (see [Choose Your Setup](#choose-your-setup) for WSL and macOS).

After choosing **1**, setup asks how people will reach ePHEM:

| Choice | Address | What runs |
|---|---|---|
| **1) Reverse proxy (nginx) run by setup on this server** | `https://your.domain` or `http://SERVER_IP` | Production. nginx in front of Odoo, on ports 80/443: domains, HTTPS (a Let's Encrypt certificate, or [your own](#a-certificate-of-your-own)), RPC blocking. It can also be the way in to [sites of other servers](#sites-of-other-servers) |
| **2) Reverse proxy you run yourself (nginx, Apache, etc.)** | `https://your.domain`, served by your proxy | Production. Odoo only, with workers; your proxy holds the domain and HTTPS, either **a)** on this server, installed outside Docker, or **b)** on another machine. Setup gives you a ready config file for nginx or Apache; for another proxy, use it as an example |
| **3) No reverse proxy, Odoo on a port** | `http://SERVER_IP:8069`, or the port you choose | Training or temporary. Odoo only: no nginx, no domain, no HTTPS. Not recommended for real production |

> The numbers changed in December 2026: direct access was 1, nginx 2 and the
> other machine's proxy 3. Setup marks the one a server runs now, and Enter keeps it.

The choice is saved as `SERVER_ACCESS` in `.env` (`direct`, `nginx` or `proxy`). To change
your mind later, run `bash setup.sh` again, choose **1**, then another option.
Nothing is lost when you switch: while Odoo is reached directly, nginx's config
and certificates stay on disk, and choosing nginx again brings the domains and
HTTPS back as they were. Databases are never touched.

With direct access setup also asks for the port (8069 by default) and saves it
as `DIRECT_PORT` in `.env`. To change it later, run `bash setup.sh` again, or
set `DIRECT_PORT` in `.env` and run `docker compose up -d odoo`. The port
inside the container stays 8069 whatever you choose: do not edit `xmlrpc_port`
in `odoo.conf` for this, as the container's health check and the restart
commands wait on 8069 inside the container and would never see Odoo come up.

Direct access (**No reverse proxy, Odoo on a port**) is for a training or a
temporary setup, not for real production. It is plain HTTP, so passwords
travel unencrypted: use it on a closed network or VPN. It is not the choice
for a server behind another machine's proxy either (that is choice 2): Odoo
would not trust that proxy's headers and would see every user as the proxy's
address. Odoo then also answers `/xmlrpc` and `/jsonrpc` (nginx blocks
them), and runs in threaded mode (`workers = 0`) so the live updates work on
that port. The domain and SSL items in `bash manage.sh` need nginx and say so.

**Reverse proxy you run yourself** (`proxy`) first asks where it runs:

```
  Where does your proxy run?
  a) On this server, installed outside ePHEM's Docker setup (your own nginx on 80/443)
  b) On another machine (a ministry's edge proxy, for example)
```

**a) On this server** is for a server whose nginx (or Apache) is already
installed and serves other sites on 80/443. Odoo is published on
`127.0.0.1:8069` and `127.0.0.1:8072` only (`PROXY_BIND_HOST=127.0.0.1` in
`.env`), which no other machine reaches, so setup asks only for the domain:
no proxy address, no firewall. It writes the same config file as for another
machine, pointing at 127.0.0.1. Get the certificate first (for example
`sudo certbot certonly --nginx -d your.domain`), then follow the steps at the
top of the file. On a Docker older than version 28, a machine on the same
network can still reach a port published on 127.0.0.1: the Security check
says so; update Docker.

**b) On another machine** is for a ministry that runs its own edge proxy
with the domain and the certificate, and passes requests to this server.
Setup asks three things, saved in `.env`:

| Key | What |
|---|---|
| `PROXY_BIND_HOST` | the address of this server the proxy connects to; Odoo is published there only, on 8069 (web) and 8072 (live updates) |
| `PROXY_FROM` | the proxy machine's address as this server sees it; may stay empty until it is known |
| `PROXY_DOMAIN` | the domain the proxy serves |

Odoo then runs with workers and `proxy_mode`, so it sees each user's real
address and knows the site is HTTPS. Because Odoo trusts the proxy's forwarded
headers, nobody else should reach those two ports: `scripts/proxy-firewall.sh`
puts a rule in Docker's `DOCKER-USER` chain (ufw does not see Docker's ports)
that lets only `PROXY_FROM` in, through a systemd unit that restores it after
a reboot. `bash scripts/proxy-firewall.sh status` shows it.

The proxy's address is often unknown when the server is prepared (another
team's machine, sometimes set up after a penetration test). Leave
`PROXY_FROM` empty then: no firewall is installed, Odoo answers any machine
that reaches `PROXY_BIND_HOST`, and the security check says so. Once the
proxy is in use, `bash scripts/proxy-firewall.sh detect` lists the machines
connected to Odoo (the proxy holds the live update connections open while
anyone is logged in). Put its address in `.env` as `PROXY_FROM=` and run
`bash scripts/proxy-firewall.sh apply`.

The proxy machine needs a matching config, and setup writes it twice, with
this server's address and the domain already in it. Copy the one for what
that machine runs; its first lines say how to install it and which two ports
of this server it must reach.

| File | For | What it carries |
|---|---|---|
| `nginx/proxy/PROXY_DOMAIN.conf` | nginx 1.18 and newer | The protections of the nginx this stack runs (security headers, login throttle, RPC endpoints closed, database manager closed, Secure session cookie), plus gzip, HTTP/2 and a cache for the static files |
| `nginx/proxy/PROXY_DOMAIN.apache.conf` | Apache 2.4 (checked on 2.4.52) | The same headers, cookie flags, closed paths, upload limit, gzip and HTTP/2. **No login throttle and no flood limit**: Apache ships no limit on requests per address. On the internet, add `mod_evasive`, `mod_qos` or fail2ban on that machine. No cache for the static files |

Changing the upload limit or the RPC endpoints in `bash manage.sh` rewrites
both: copy the file again then. `bash scripts/test-proxy-apache.sh` runs the
Apache one in a real Apache on a developer machine.

Whatever the proxy, it must reach two ports of this server, on
`PROXY_BIND_HOST`:

| Port | What |
|---|---|
| 8069 | the site itself |
| 8072 | chat, notifications and live updates (`/websocket`) |

With 8069 alone the site opens and the chat stays silent.

For HAProxy, a cloud load balancer or another reverse proxy, setup writes
nothing: whoever runs it writes its config, with the two files above as the
list of what it must do.

- Send every request to port 8069, and everything under `/websocket` to
  port 8072, with the WebSocket upgrade.
- Set `X-Forwarded-Host` to the domain, `X-Forwarded-Proto` to `https`, and
  `X-Forwarded-For` to the client's address (set, not appended: whatever a
  client wrote there must not count). Odoo reads the other two only when
  `X-Forwarded-Host` is there.
- Carry the protections of the nginx file, which Odoo does not have on its
  own: `/web/database/` refused, the RPC endpoints refused (or open to the
  addresses you allow), logins throttled, the security headers, `Secure` on
  the session cookie, and an upload limit.

The upload limit and RPC settings in `bash manage.sh` change the two written
files only: with another proxy, change them in its own config.

### Where the database is

Setup then asks one more thing, whichever way in you chose:

```
Where is the database?
  1) On this server, in ePHEM's own container
  2) On another server: a PostgreSQL that ePHEM connects to over the network
```

**1** is the default and what every server installed before this question
runs. **2** is for a ministry that keeps its databases on a separate
PostgreSQL server, its own or a managed one. The answer is saved as
`SERVER_DATABASE` in `.env` (`local` or `external`) and works with each of
the three ways in. Demo and Developer modes are not asked: they always have
their own container.

With the database on another server, setup asks:

| Key in `.env` | What |
|---|---|
| `DB_HOST` | the name written in that server's certificate (or its address, when the certificate is issued to the address) |
| `DB_HOST_IP` | the address of that name, when no DNS knows it (a name made up for the certificate); empty otherwise |
| `DB_PORT` | 5432 unless that server uses another |
| `DB_ROLE` | the role ePHEM logs in with there |
| `DB_PASSWORD` | its password there (typed hidden; press Enter and setup makes a strong one for the administrator to set). 12 characters or more, from letters, digits and `_ . ~ + = @ % ^ , : / -`; other signs do not survive the files it is kept in, and setup refuses them. The request page says so to the administrator who sets it |
| `DB_SSLMODE` | how the connection is protected, see below |

**How the connection is protected.** Setup asks, and the first answer is
the default:

| Choice | `DB_SSLMODE` | What it gives | What it needs |
|---|---|---|---|
| **1) Encrypted, certificate checked** (recommended) | `verify-full` | nobody can read along, and no machine can pose as the database server | the server's certificate file |
| **2) Encrypted, certificate not checked** | `require` | nobody can read along; a machine on the network that poses as the database server would not be noticed | TLS switched on there, no file |
| **3) Not encrypted** | `disable` | nothing: everything crosses the network readable | nothing |

Take **1** whenever you can. The file it needs is the **certificate
authority file** that signed the server's certificate, a public `.crt` or
`.pem` file its administrator gives you; setup copies it to
`db-client/ca.crt`. It does not have to be bought and needs no domain name.

**Where that file comes from.** ePHEM does not mind who signed the database
server's certificate: it needs the public file of whoever did. In order of
preference:

1. **The organisation's own certificate authority, or the cloud provider's**
   for a managed database (offered there as a download). Give setup the
   root certificate of that authority. When the server certificate is
   renewed, nothing changes on the ePHEM server as long as the same
   authority signs it.
2. **A self signed certificate**, where there is no authority. It protects
   the connection just as well: what protects it is that ePHEM checks the
   certificate, not who signed it. That certificate itself is then the file
   to give to setup, and a replaced certificate means running setup again
   with the new file.

Either way the file is PEM text (it starts with
`-----BEGIN CERTIFICATE-----`); intermediate certificates go in the same
file, one after the other. Take it from the database administrator as a
file (`scp`, a download), not as text copied from a screen: one changed
character and it is no certificate any more. Setup reads the file when you
give its path and refuses a damaged one there. ePHEM logs in with a role
and a password; it cannot present a certificate of its own (client
certificates), so a server that demands one cannot be used.

A self signed certificate is made on the database server in one command:

```bash
# on the database server; server.key stays there, server.crt is public
openssl req -x509 -newkey rsa:3072 -nodes -days 3650 \
  -subj "/CN=db.ephem.local" -addext "subjectAltName=DNS:db.ephem.local" \
  -keyout server.key -out server.crt
```

The name can be made up, as here (setup asks for the server's address next
to it), or the certificate can be issued to the address
(`subjectAltName=IP:10.0.0.5`). Mind its last day: once a checked
certificate has expired Odoo cannot connect at all. ePHEM watches that day
itself. From 30 days before, the first screen of `bash manage.sh` shows a
warning, the nightly backup writes one into its log, and the check says it;
the status screen (v) shows the days left at any time. A certificate
renewed by the same authority needs nothing on the ePHEM server; a new self
signed one is given to setup again (`bash setup.sh`, with its file).

**2** is for a server that has TLS on but whose certificate file you cannot
get. **3** is for two servers alone on a network (a direct cable, a private
VLAN nobody else is on), and is refused outright when the database
server's address is a public one. With either, setup, the check and the
Security check of `bash manage.sh` say each time what is left open, and the
status screen shows it. To move up later, run `bash setup.sh` again: the
answer changes only once the database server has passed the check with it.

Whatever the choice, never a silent fall back: ePHEM does not use
PostgreSQL's `prefer`, which drops to no encryption without a word. With
**2**, a server that stops offering TLS is refused, not talked to in clear.

What is fixed, with no setting to weaken it:

- **The role is not an administrator.** `LOGIN` and `CREATEDB`, nothing
  else. A superuser, a role that can create roles, or the administrator
  account of a managed service is refused: whoever takes over an addon
  would hold that server.
- **Odoo starts only after the other server has passed a check**
  (`scripts/external-db.sh`), run from inside a throwaway Odoo container, so
  it sees what Odoo will see. Refused means nothing changed: a server that
  ran on its own container keeps running on it, and one that already ran on
  another server keeps the settings it works with. The same holds when the
  setup run is stopped halfway.
- **ePHEM touches only its own databases there.** The lists, the nightly
  backup, restore and delete work on the databases its role owns and never
  on another system's.

**Chat and live updates.** Odoo keeps one connection open all day on the
database named `postgres` and listens there; every chat message and
notification is announced through it. Three things on a separate database
server silently break that, and the check tests each of them for real (it
sends a notification on one connection and waits for it on another):

- a `pg_hba.conf` line that lets the role into its own database only: it
  must say `all` databases
- a connection pooler in transaction mode in between (PgBouncer with
  `pool_mode = transaction`): give ePHEM the PostgreSQL port itself, or a
  session mode pool
- a firewall that drops idle connections: ePHEM sends a keepalive packet
  every minute on its database connections so that this one is never idle

```bash
bash scripts/external-db.sh request   # one page for the administrator of that server:
                                      # what ePHEM needs, with this server's address in it
bash scripts/external-db.sh check     # is the connection safe, is that server fit, does the
                                      # chat path work? changes nothing; also part of the
                                      # Security check in bash manage.sh
```

Day to day nothing else changes. `bash manage.sh` creates, snapshots,
restores and deletes databases as before, the nightly `scripts/backup.sh`
dumps them over the same connection, and module updates run as
before. Uploaded files (the filestore) stay on this server, so its backups
still matter exactly as much. Backups of the whole PostgreSQL server
(point in time recovery) belong to whoever runs it. The status screen shows
the database server and whether it answers.

**Moving a server that already has databases.** Run `bash setup.sh`,
choose **1**, then "On another server" for the database. Setup lists the
databases this server keeps in its own container and asks what should happen
to them:

1. **Move them** (recommended). Once the other server has passed its check,
   setup stops Odoo, copies each database over, compares each copy with its
   original (the same tables, the same number of rows), and starts Odoo on
   the copies. The site is offline for the time of the copy. If a name is
   already taken on the other server, or a copy fails, nothing changes: the
   copies of that run are taken away again and ePHEM runs on as before.
2. **Leave them here.** ePHEM starts on the other server with no database,
   and setup goes on only when you type the word it asks for. One can still
   be moved by hand later: a snapshot of it before the change (`bash
   manage.sh`, Databases (**d**), open it, then **s**), restored after
   (Databases (**d**), then **r**).

Either way the originals stay in this server's volume (`postgres-data`),
switched off and untouched, and the files (the filestore) stay on this
server. Nothing is deleted: the volume and the databases on the other server
stay until you remove them yourself.

Going back to this server's own container is `bash setup.sh` and "On this
server". Setup moves nothing in that direction: the container comes back
with the databases as they were on the day of the move, and what was written
on the other server since then comes over by snapshot and restore, as in 2.

**Preparing the other server** is its administrator's work
(`bash scripts/external-db.sh request` prints what to ask for). On a
PostgreSQL you run yourself it comes down to: `listen_addresses` on the
private address only, `ssl = on` with a certificate that names the server,
one line in `pg_hba.conf`
(`hostssl  all  ROLE  EPHEM_SERVER_ADDRESS/32  scram-sha-256`; `host` in
place of `hostssl` only for the choice "Not encrypted"), the
firewall open on port 5432 to the ePHEM server only, and the
`postgresql-contrib` package for the `pg_trgm` and `unaccent` extensions.
Keep both servers in the same site: a page makes hundreds of queries.

**Document converter.** Setup then asks whether to install the office
converter (`borrs/ephem-office`, LibreOffice in its own container with no
route out, about 600 MB). It lets ePHEM AI read older Office, OpenDocument
and RTF files (`.doc`, `.ppt`, `.rtf`, `.odt`); without it those files are
reported as unreadable, while `.docx`, `.pptx`, `.xlsx` and PDF are read
either way. The answer is saved as `OFFICE_CONVERTER` in `.env` (`1`, or
empty, installed; `0` not installed). Run setup again, or use
`bash manage.sh`, Maintenance (`m`), then `o`, to switch it either way.
Servers set up before this question keep their converter.

### Configure Your Settings

When you run `bash setup.sh` and choose **1**, the script creates a `.env` file from the template and immediately stops to ask you to fill it in. Open it:

```bash
nano .env
```

**Required — set real passwords:**

```env
POSTGRES_PASSWORD=your_strong_password_here
ODOO_ADMIN_PASSWORD=your_master_password_here
```

**Recommended for production — set your domain:**

```env
DOMAIN=ephem.health.gov.xx
SSL_EMAIL=admin@health.gov.xx
```

> **Generate strong passwords:** `openssl rand -base64 24`

> **New to `nano`?** Arrow keys to move, type to edit. `Ctrl+O` then `Enter` to save, `Ctrl+X` to exit.

Once saved, run setup again:

```bash
bash setup.sh
```

### Set Up SSL

`bash setup.sh` asks for the domain name, then which certificate:

1. **Let's Encrypt** (Enter): free, issued and renewed by itself. Setup asks
   for an email and gets the certificate at the end of the same run.
2. **Your organisation's own**: for a server Let's Encrypt cannot reach, or
   where certificates come from your own authority. Setup asks for its
   files: see [A certificate of your own](#a-certificate-of-your-own).

Either way the site is on HTTPS before anyone opens it. Create the first
database only then: on plain HTTP its passwords cross the network readable.

When the Let's Encrypt attempt could not work yet (the DNS record was not
there), run setup again once it is, or do it by hand:

```bash
bash scripts/ssl-setup.sh ephem.health.gov.xx admin@health.gov.xx
```

> **Let's Encrypt prerequisite:** ports 80 and 443 must be reachable from the internet, and your domain's DNS must already point to the server's public address. Let's Encrypt fails if either is missing: it checks the domain by connecting to it from outside. A server on an internal network cannot use it; use a certificate of your own.

### A certificate of your own

For a server that cannot use Let's Encrypt: the internet does not reach it
(an internal network, a VPN), or your organisation issues its certificates
itself or buys them from an authority. You bring the files, the nginx on
this server serves them, and Let's Encrypt is asked nothing.

**What you need**, from your authority, as it gave them (text files such as
`.pem`, `.crt`, `.cer`, `.key`, or their binary form):

| File | What it is |
|---|---|
| The certificate | For the domain of this server (or `*.your.domain`). It must list the domain as a "subject alternative name" |
| Its key | Made together with the request to the authority. **Without a passphrase**: nginx starts unattended and cannot ask for one |
| The chain | The authority's own certificate(s), when it gave any (often called *chain*, *intermediate* or *ca-bundle*). Without it some browsers and phones refuse the site |

The order does not matter, and one file that holds all of them works too.
A `.pfx` or `.p12` file is turned into text first:
`openssl pkcs12 -in FILE.pfx -out all.pem -noenc` (older openssl: `-nodes`).

**On a new server**, copy the files to it, run `bash setup.sh`, give the
domain, choose **2** and give the paths of the files. HTTPS is on at the end
of the run.

**On a server that already runs**, from the menu (`bash manage.sh`, `w`,
then `o`), or:

```bash
# the first time for a domain: turns HTTPS on for it, or adds it to the ones served
bash scripts/own-cert.sh install ephem.health.gov.xx /root/ephem.crt /root/ephem.key /root/chain.crt

# only look: what the files hold, and whether they would be accepted. Changes nothing
bash scripts/own-cert.sh check /root/ephem.crt /root/ephem.key /root/chain.crt

# what is on this server, until when, and which domains use it
bash scripts/own-cert.sh list
```

Before anything changes, the files are checked: the key belongs to the
certificate and has no passphrase, the certificate is in date and is for
the domain, the chain fits. Then nginx tests the result. A refusal says why
in plain words and leaves the server exactly as it was. At the end the
script asks nginx for the domain and compares the certificate it answers
with.

ePHEM keeps its own copy inside the same store as the Let's Encrypt
certificates (a Docker volume only root reads), so the files you gave are
not needed on the server afterwards. Keep them where your organisation
keeps its keys, off this server: the backups do not hold them, and a
rebuilt server needs them again. Then delete the key on the server.

**Renewing is yours.** Nobody can renew such a certificate for you. From
30 days before its end, the first screen of `bash manage.sh` shows a
warning and the nightly backup writes one into its log; the Web access
screen (`w`) shows the day and the days left for every domain. Put the next
one in the same way, with no downtime:

```bash
bash scripts/own-cert.sh install /root/ephem-2028.crt /root/ephem.key /root/chain.crt
```

**An authority browsers do not know.** A certificate from your
organisation's own authority is trusted only by computers that were told to
trust that authority (your IT installs its root certificate on them, usually
for every machine at once). On any other device the browser warns. The
script says so when it sees such a certificate; it cannot change it.

**Several domains.** A certificate with a star (`*.health.gov.xx`) covers
every name one level under it, so `bash scripts/add-domain.sh
training.health.gov.xx` then adds the domain with it, without Let's Encrypt
and without looking at DNS. A domain with no certificate of yours still
goes to Let's Encrypt: both kinds live side by side on one server. When
more than one of your certificates covers a domain, one that names the
domain itself goes before one with a star, and of two alike the one that
ends later; one past its end is used only when there is nothing else.

**Going back to Let's Encrypt**, or taking a certificate off the server:

```bash
bash scripts/own-cert.sh remove ephem.health.gov.xx     # the name shown by "list"
```

It says what each of its domains is served with afterwards. A domain that
would be left with no certificate is offered a Let's Encrypt one first, and
nothing is removed when that fails. Removing a domain
(`bash scripts/remove-domain.sh`) never deletes a certificate of yours.

### Open ePHEM

Open your browser:

- **With SSL:** `https://ephem.health.gov.xx`
- **With domain, no SSL yet:** `http://ephem.health.gov.xx`
- **Without domain:** `http://YOUR_SERVER_IP` (shown by the setup script)
- **Direct, no nginx:** `http://YOUR_SERVER_IP:8069` (or the port chosen at setup)

Fill in the database creation form:

| Field | What to enter |
|-------|--------------|
| **Master Password** | Your `ODOO_ADMIN_PASSWORD` |
| **Database Name** | Your subdomain (e.g. `ephem`) or any name |
| **Email** | Your admin email |
| **Password** | Admin user password |
| **Language** | Your language |
| **Country** | Your country |

Click **Create Database** (takes 1–2 minutes). 🎉

---

## Mode 2 — Demo / Evaluate

For trying ePHEM on any machine — locally or on a cloud server — without any development intent.

Run `bash setup.sh` and choose **2**. The script:

- Creates a `.env` with auto-generated passwords (no editing needed)
- Skips domain and SSL — Odoo is exposed directly on port 8069
- Starts ePHEM and shows you the URLs to access it

At the end you'll see:

```
Your demo is available at:
  http://localhost:8069        (on this machine)
  http://YOUR_SERVER_IP:8069  (from other devices on the network)
```

When you're done:

```bash
docker compose down        # stop (keep data)
docker compose down -v     # stop and delete all data
```

---

## Mode 3 — Developer

For collaborators who want to edit ePHEM custom addons locally, with live reloading and PyCharm integration.

### macOS: Native Developer Setup

On a Mac, mode 3 asks one more question:

```
How should the developer setup run on this Mac?

  1) Native (recommended on Mac) — Odoo runs on macOS itself: Homebrew PostgreSQL 16, one
                                  Python virtualenv, instances on :8010, :8020, :8030
  2) Docker (as before)          — the containers of scripts/dev-instances.sh
```

**Native** runs Odoo 18 straight on macOS: no VM between Odoo and your files, and a restart takes a couple of seconds. `setup.sh` hands off to `scripts/macos/install.sh`, which installs Homebrew (if missing), PostgreSQL 16 as a service, the Odoo 18.0 source, a Python 3.12 virtualenv with the packages of the `borrs/ephem` image, the patched wkhtmltopdf, and then creates the instances in `~/Developer/ephem` (this repo stays where it is):

| Instance | URL | Database | Addons folder |
|---|---|---|---|
| 1 | `http://localhost:8010` | `ephem_1` | `~/Developer/ephem/odca1/` |
| 2 | `http://localhost:8020` | `ephem_2` | `~/Developer/ephem/odca2/` |
| 3 | `http://localhost:8030` | `ephem_3` | `~/Developer/ephem/odca3/` |

Each `odcaN/` has the same layout as in the Docker developer stack: `odcaN/ePHEM-core/` is a git worktree of one ePHEM clone, on its own local branch `odcaN/18_ephem_2` that tracks `origin/18_ephem_2`, and other repositories of that instance go next to it (`bash scripts/macos/dev.sh repo add 3 borse/ePHEM_uganda`). A `CLAUDE.md` in `odcaN/` describes the instance for a coding agent started there.

```bash
bash manage.sh                               # the native menu (bash manage.sh --docker: the Docker one)
                                             #   type `new` there to add an instance (asks the number, the branch, the database),
                                             #   `remove 4` to delete one (asks first)
bash scripts/macos/dev.sh status             # ports, databases, branches, running or not
bash scripts/macos/dev.sh restart 2
bash scripts/macos/dev.sh update 2 eoc_base  # update modules on ephem_2, then start again
bash scripts/macos/dev.sh logs 2
bash scripts/macos/dev.sh switch 2 18_national_main
bash scripts/macos/dev.sh backup 2           # and: restore 2
```

Already on the Docker developer stack? `bash manage.sh` offers the move to native when it opens (or `bash scripts/macos/from-docker.sh`): your repositories, branches, uncommitted work and databases (with their filestores) come along, and removing the Docker stack is offered at the end.

Full guide (layout, branches and merging back, PyCharm, restoring a database from another machine, differences from the image): **[docs/macos-native-dev.md](docs/macos-native-dev.md)**.

**Docker (as before)** continues with the rest of this section, unchanged. Everything below describes the Docker developer setup, which is the only one on Linux and Windows (WSL).

### Developer Prerequisites

- **Docker** — `setup.sh` installs/checks it for you (see [Quick Start](#quick-start)); on Linux it also adds you to the `docker` group
- **Git** — install it first (see [Step 1 — Install Git](#step-1--install-git)); on Windows, use git inside WSL
- **PyCharm** — [Community Edition](https://www.jetbrains.com/pycharm/download/) (free) or Professional
- **Collaborator access** on `borse/ePHEM` — request this from the ePHEM team before running setup

### GitHub SSH Key

New to SSH keys? An SSH key is a passwordless way to prove who you are to GitHub. Developer mode uses **your personal key** — the same identity you'd use to push code. `setup.sh` checks this automatically and, if it fails, prints these exact steps, so you can also just run setup and follow along.

For it to work, **both** of these must be true:

1. An SSH key exists on this machine and is added to your GitHub account.
2. Your GitHub username has **collaborator access** to `borse/ePHEM` (ask the ePHEM team to add you).

> **On Windows:** do all of this inside the **Ubuntu (WSL)** terminal, not PowerShell. The key must live in WSL's `~/.ssh` — that's the one `setup.sh` uses.

**Step 1 — Do you already have a key?** If this prints a line, skip to Step 3:

```bash
cat ~/.ssh/id_ed25519.pub
```

**Step 2 — If not, create one** (press Enter at every prompt to accept defaults):

```bash
ssh-keygen -t ed25519 -C "your@email.com"
```

**Step 3 — Add the public key to GitHub:**

1. Copy the full output of `cat ~/.ssh/id_ed25519.pub`
2. Go to [github.com/settings/keys](https://github.com/settings/keys)
3. Click **New SSH key**, paste, and save

**Step 4 — Verify it works:**

```bash
ssh -T git@github.com
# Hi yourname! You've successfully authenticated...
```

**Troubleshooting**

- **`Permission denied (publickey)`** — the key isn't on your GitHub account (redo Step 3), or you're on Windows but generated the key outside WSL (regenerate it in the Ubuntu terminal).
- **Authenticates as the wrong user, or "Repository not found" when cloning** — that account isn't a collaborator on `borse/ePHEM` yet. Send your GitHub username to the ePHEM team.
- **Have several keys?** Make sure the right one is offered: `ssh-add ~/.ssh/id_ed25519` (start the agent first with `eval "$(ssh-agent -s)"`).
- **Asked for the key's passphrase over and over** (every `git` command; the menus report "unreachable or slow" or "could not list") — the key has a passphrase and no ssh-agent holds it. `manage.sh` and `setup.sh` notice and offer to load it once per run. To keep it loaded across terminals on WSL or Linux, install keychain (`sudo apt install -y keychain`) and add one line to `~/.bashrc`:

  ```bash
  eval "$(keychain --eval --quiet id_ed25519)"
  ```

  It asks the passphrase once per boot and every new terminal reuses the same agent. Without keychain, the plain form asks once per terminal:

  ```bash
  [ -n "$SSH_AUTH_SOCK" ] || { eval "$(ssh-agent -s)" >/dev/null; ssh-add ~/.ssh/id_ed25519; }
  ```

### Returning Developers

In developer mode the script first asks whether this machine was set up before:

```
Have you already set up the ePHEM dev environment on this machine before? [y/N]:
```

- **First-time (`N` or just press Enter)** — installation continues straight away. No menu, no clicks.
- **Returning (`y`)** — three choices:

```
  1) Open the management menu now          (bash manage.sh)
  2) Re-run setup: refresh containers, add instances, change the layout
  3) Exit
```

Day-to-day work is `bash manage.sh`, and choice 1 simply opens it: status, addons (pull, fetch & switch a branch, local changes), restart + logs, module updates, doctor (prerequisites, then the log scan), databases, the stack (start, stop, recreate, change the roster, full reset) and the app image (with the wrong-architecture fix and a diagnosis when a pull fails). See [The menu in developer mode](#the-menu-in-developer-mode).

Re-running setup (choice 2) is for the installation itself: refreshing the containers against `.env`, adding an instance to a multi-instance stack, or switching between the single and multi-instance layout. It never touches an addons folder that already holds a checkout.

### What the Script Sets Up

When you choose mode 3, `setup.sh`:

1. Verifies your GitHub SSH access
2. Asks which branch to work on (`18_ephem_2` recommended)
3. Clones the addons repo with **full write access** (not depth-limited)
4. Creates `docker-compose.override.yml` with:
   - `addons/` mounted **read-write** (live editing — no container rebuild needed); the ePHEM clone is `addons/ePHEM-core/`, and other repositories added later sit next to it (see [Adding more addons repositories](#adding-more-addons-repositories))
   - Nginx and Certbot disabled — Odoo is accessed directly on `:8069`
5. Writes a developer `odoo.conf` with:
   - `workers = 0` — threading mode, simpler for local use
   - `log_level = debug` — verbose output in the logs
   - `dev_mode = reload,qweb,werkzeug,xml` — enables live asset reloading in the browser

> `docker-compose.override.yml` is picked up automatically by Docker Compose. Add it to `.gitignore` — do not commit it.

### Open in PyCharm

1. Open PyCharm
2. **File → Open** → select the `addons/` folder
3. PyCharm opens with all ePHEM modules in the project tree

Your project structure will look like:

```
addons/
└── ePHEM-core/            ← the ePHEM clone (git); other repositories sit next to it
    ├── eoc_base/
    ├── eoc_signals/
    ├── eoc_actors/
    ├── eoc_incident_management/
    ├── eoc_dashboard/
    ├── ...
```

PyCharm treats each subfolder that is a git clone as its own VCS root (**Settings → Version Control → Directory Mappings**), so commits and branch switching stay per repository.

PyCharm Community understands Odoo's Python and XML — you get full autocomplete, go-to-definition, and error highlighting without any extra configuration.

### Docker Plugin for PyCharm

The Docker plugin lets you start, stop, and restart containers and watch live logs — all from inside PyCharm without touching a terminal.

**Install:**

1. **Settings → Plugins** → search "Docker" → Install → restart PyCharm
2. **Settings → Build, Execution, Deployment → Docker** → click `+` → select **Unix socket** (auto-detected)
3. A **Services** panel appears at the bottom (**View → Tool Windows → Services**)

From the Services panel you can:

- See all running containers
- Start / stop / restart `ephem-app` with one click
- View live logs per container in a dedicated tab — persistent across PyCharm restarts

> **Permission denied in the Docker plugin?** Your user isn't in the `docker` group or the session hasn't picked it up yet. See [Permission denied connecting to Docker](#permission-denied-connecting-to-docker) in Troubleshooting.

### Development Cycle

The whole loop is one command: **`scripts/dev-logs.sh`** restarts Odoo and streams the colored logs — and can update or install modules first. Wire it to a green ▶ in PyCharm (see [Colored Logs + One-Click Restart in PyCharm](#colored-logs--one-click-restart-in-pycharm)) and each step below becomes a single click.

**Edit → Restart → Test:**

1. Edit any file in `addons/ePHEM-core/` in PyCharm.
2. Restart Odoo and watch the logs:

   ```bash
   bash scripts/dev-logs.sh          # restart + tail colored logs
   ```

3. Test at `http://localhost:8069`.

**Update a specific module** (needed after XML / view / data-file changes — `-d` is your database name):

```bash
bash scripts/dev-logs.sh -u your_module -d yourdb      # update, restart, then tail
bash scripts/dev-logs.sh -u mod1,mod2 -d yourdb        # several at once
```

> **Multi-instance?** Put the instance name first — the database is filled in for you: `bash scripts/dev-logs.sh 1 -u your_module`.

**Watch logs / filter for errors:**

```bash
docker compose logs -f odoo                                          # all logs
docker compose logs -f odoo 2>&1 | grep -E "ERROR|Traceback|WARNING" # errors only
```

**Under the hood** — if you ever need the raw commands `dev-logs.sh` wraps:

```bash
docker compose restart odoo
docker compose exec odoo odoo -u your_module -d yourdb --db_host db --db_user odoo \
  --db_password "$(grep '^POSTGRES_PASSWORD=' .env | cut -d= -f2-)" --stop-after-init --no-http
# or the interactive helper:
bash scripts/update-modules.sh
```

> **Tip:** Python changes reload on restart (dev mode, `workers=0`). XML / CSS / QWeb changes need `-u <module>` (or a browser reload with `dev_mode` on).

### Switching to a New Remote Branch

A teammate just pushed a new branch (e.g. `18_national_dev_new_IAP_levels`) and your `git branch -a` doesn't see it? Developer mode clones with `--single-branch`, so the remote refspec only tracks the branch you originally chose. To pull in any other branch, use the management menu:

```bash
bash manage.sh    # s (Switch a branch), choose the repository, then f fetches the new branches
```

In a multi-instance checkout the Addons item first shows the roster with the branch each instance's `ePHEM-core` clone is on and asks which instance to work in (Enter keeps the pinned one), so a branch never lands in the wrong folder. It then lists the sources in that folder and asks which one to work on (Enter = `ePHEM-core`). The branch name is checked against origin before anything changes, uncommitted work comes along when it does not conflict (git refuses the switch otherwise), and afterwards the menu offers to restart or update modules on that same instance.

What runs inside the folder:

```bash
git config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*"
git fetch origin <branch>
git switch <branch>
```

The first command rewrites the clone's refspec so future `git fetch` calls pick up **all** remote branches — a one-time fix for the `--single-branch` clone.

> **Manual equivalent:** run the three commands above from inside the target clone (`cd odca2/ePHEM-core` or `cd addons/ePHEM-core` first). The menu item is exactly this, with prompts.

### Multi-Instance Dev — Several Odoo Servers Side by Side

When you need to run two or more Odoo servers at once on the same machine — comparing two branches, testing a feature branch against `18_ephem_2`, or running a per-developer sandbox — choose the multi-instance layout in setup:

```bash
bash setup.sh    # → 3 (Developer), then 2 (Multi-instance) at the layout question
```

Setup hands off to `scripts/dev-instances.sh`, which spins up named instances sharing a single Postgres container but with separate databases, ports, addons folders, and configs. Later, add or remove an instance from `bash manage.sh`, Maintenance (`m`), then `e`, or with the commands further down:

| Instance name | URL | Database | Addons folder (mounted) | ePHEM clone |
|---------------|-----|----------|-------------------------|-------------|
| `1` | `http://localhost:8010` | `ephem_1` | `odca1/` | `odca1/ePHEM-core/` |
| `2` | `http://localhost:8020` | `ephem_2` | `odca2/` | `odca2/ePHEM-core/` |
| `3` | `http://localhost:8030` | `ephem_3` | `odca3/` | `odca3/ePHEM-core/` |

Each `odcaN/` folder is the parent mounted into its container; repositories added from `bash manage.sh` (`+`) go next to `ePHEM-core/` in the same folder and only that instance sees them.

The same ports are open on the LAN by default, so a phone or a colleague on the same network can use `http://<this machine's LAN IP>:8030` (on WSL2 that is the Windows adapter address, shown by `ipconfig`; allow the port in Windows Defender Firewall if the first connection is blocked). Set `DEV_BIND_HOST=127.0.0.1` in `.env` and rerun `up` to keep the instances on this machine only.

Pin each instance to a branch when you start it:

```bash
bash scripts/dev-instances.sh up 1:18_ephem_2 2:18_national_main 3
bash scripts/dev-instances.sh status      # ports + URLs + health
bash scripts/dev-instances.sh down        # stop (keep data)
bash scripts/dev-instances.sh down -v     # stop + wipe DB / filestore
bash manage.sh 2                          # everything else, per instance (see The menu in developer mode)
```

In PyCharm, make **one Shell Script run config per instance** — `scripts/dev-logs.sh a`, `scripts/dev-logs.sh b`, `scripts/dev-logs.sh c` — for a dedicated green ▶ + colored log stream per server.

### Colored Logs + One-Click Restart in PyCharm

`scripts/dev-logs.sh` is the one command you'll use all day. It **restarts Odoo and streams its colored logs**, and can optionally **update or install modules first** — all in one step. Bind it to PyCharm's green ▶ and your whole edit → restart → test loop becomes one click. (In developer mode `setup.sh` sets `ODOO_PY_COLORS=1`, so the colors come from Odoo itself — no log-highlighting plugin needed.)

**What to type where — the script path depends on your OS:**

| Your machine | Script path to paste into PyCharm |
|--------------|-----------------------------------|
| **Linux / Mac** | `/full/path/to/ephem-deploy/scripts/dev-logs.sh` |
| **Windows (WSL)** | `\\wsl.localhost\Ubuntu\home\<you>\ephem-deploy\scripts\dev-logs.sh` |

> The Windows form is a UNC path — PyCharm runs on Windows but the script lives inside WSL, so it reaches it over `\\wsl.localhost\...`. `setup.sh` prints the exact path for your machine at the end of developer setup; copy it from there.

**Make the ▶ button (one time):**

1. **Run → Edit Configurations… → ➕ → Shell Script**
2. **Script path:** paste the path for your OS from the table above
3. **Script options:** what to do — see the table below (leave empty for a plain restart)
4. **Name:** e.g. `Odoo: restart + logs` → **OK**
5. Click the green ▶. The red ⏹ stops the *log view* only — the container keeps running.

**What goes in "Script options":**

*Single-instance* (the normal developer setup) — updates need your database name via `-d` (the DB you created in the browser; leave it out for a plain restart):

| Script options | What happens |
|----------------|--------------|
| *(empty)* | restart Odoo + tail logs |
| `-u eoc_signals -d yourdb` | update one module in `yourdb`, then restart + tail |
| `-u eoc_base,eoc_incident_management -d yourdb` | update several modules at once |
| `-i my_new_module -d yourdb` | install a new module, then restart + tail |

*Multi-instance* — put the **instance name first**; the database (`ephem_1`, `ephem_2`, …) is added for you:

| Script options | What happens |
|----------------|--------------|
| `1` | restart + tail **instance 1** |
| `1 -u eoc_signals` | update a module on instance 1 |
| `2 -u eoc_base,eoc_incident_management` | update several on instance 2 |

Make **one run config per scenario** — a labelled ▶ each — reusing the same script path.

**Prefer the terminal?** Identical behaviour:

```bash
bash scripts/dev-logs.sh                                   # single-instance: restart + tail
bash scripts/dev-logs.sh -u eoc_signals -d yourdb          # single-instance: update, then restart + tail
bash scripts/dev-logs.sh 1                                 # multi-instance: restart instance 1
bash scripts/dev-logs.sh 1 -u eoc_base,eoc_incident_management   # update modules on instance 1 (db auto)
```

> **Don't point the run config at `dev-instances.sh`.** That's the multi-instance *orchestrator* and needs a subcommand (`up`, `down`, `status`, `logs`) — running it with just a name prints usage. Bring the stack up once with `bash scripts/dev-instances.sh up <names…>` (or `bash setup.sh` → 3 Developer → y → 2 Re-run setup → 2 Multi-instance); the per-instance ▶ always uses `dev-logs.sh <name>`.

> Logs not colored? View them via `docker logs -f ephem-app` (or this script), not `docker compose logs` — the latter adds an `ephem-app |` prefix some viewers mis-parse. The colors come from Odoo, so they show in a plain terminal too.

### Useful Developer Commands

| What you want to do | Command |
|---------------------|---------|
| Start everything | `docker compose up -d` |
| Stop everything | `docker compose down` |
| Restart Odoo (after code changes) | `docker compose restart odoo` |
| Restart Odoo + follow colored logs | `bash scripts/dev-logs.sh` |
| View Odoo logs | `docker compose logs -f odoo` |
| View raw colored logs (no prefix) | `docker logs -f ephem-app` |
| Open Odoo Python shell | `docker compose exec odoo odoo shell -d YOUR_DB --db_host db --db_user odoo --db_password dev --no-http` |
| Open PostgreSQL console | `docker compose exec db psql -U odoo` |
| List databases | `docker compose exec db psql -U odoo -d postgres -c "\l"` |
| Check container status | `docker compose ps` |
| Pull latest Docker image | `docker compose pull && docker compose up -d` |

### Git Workflow

Work in the `addons/ePHEM-core/` folder — that's the repo you push to (or in `odcaN/ePHEM-core/` in multi-instance mode). Every other source folder is its own repository with its own remote.

**From PyCharm** (recommended):

- **Git → Commit** (`Ctrl+K`) to commit
- **Git → Push** (`Ctrl+Shift+K`) to push
- **Git → Pull** to get latest
- Branch switching: bottom-right corner of PyCharm

**From the terminal:**

```bash
cd addons/ePHEM-core
git status
git add .
git commit -m "your message"
git push
```

---

## ePHEM Custom Modules

The ePHEM custom modules live in a private repository.

**For server deploy and demo (modes 1 & 2):** The setup script generates a machine-specific deploy key and displays it at the end of the first run. Email it to **`ephem@pheoc.com`** with your country/server name in the subject. Once the team grants access, run `bash scripts/clone-addons.sh`: it downloads the modules and restarts Odoo, and asks no questions. (Running `bash setup.sh` again does the same download, after all of its questions.) Run before access is granted, it changes nothing and shows the key again.

**For developers (mode 3):** You need collaborator access on `borse/ePHEM`. Request this from the ePHEM team before running setup. Once granted, the script clones using your personal SSH key.

**A network that lets nothing out on port 22.** The modules are downloaded
over SSH. Where port 22 to `github.com` is closed, setup and
`scripts/clone-addons.sh` go through GitHub's port 443 instead
(`ssh.github.com`), by themselves, and say so in one line. GitHub's host
keys are accepted on either way only when they match the fingerprints
GitHub publishes. There is nothing to configure. A server keeps the way it
uses for as long as that way answers, and is switched to the other one when
it stops (by setup, and by a fetch or a pull in `bash manage.sh`).

**No way out to GitHub at all.** The modules can be put into
`addons/ePHEM-core` as files, by hand (from an archive, a USB stick, a file
transfer). Setup leaves a folder that holds files and is not a git clone
exactly as it is: it downloads nothing over it and deletes nothing in it.
`bash manage.sh` lists it as "not a git clone", and module updates (`u`)
work on what is in it: replace the files with the new version, then
update, and the modules that changed are updated. To have the modules from
GitHub after all: move that folder away, then `bash scripts/clone-addons.sh`.

> **While waiting for access**, ePHEM runs with standard Odoo modules. You can create databases, configure users, and explore the interface. ePHEM-specific modules appear in **Apps** after access is granted and `bash scripts/clone-addons.sh` has run. A database made before that needs **Apps → Update Apps List** once (developer mode) to see them.

### Adding more addons repositories

Odoo mounts one folder, `addons/` (`odcaN/` per instance in multi-instance mode), and that folder is a parent: `setup.sh` clones ePHEM into `addons/ePHEM-core/`, and every other repository you want on the addons path gets its own subfolder next to it. `odoo.conf` lists each subfolder in `addons_path`, `ePHEM-core` first, so a module that exists in two folders is loaded from `ePHEM-core` (the menu warns about such duplicates).

Add a repository after installation from the menu:

```bash
bash manage.sh    # + (Add a repository)
```

It asks for:

1. **The repository** — `owner/repo`, `git@host:owner/repo.git` or `https://host/owner/repo`. A local path works too.
2. **The folder name** — defaults to the repository name.
3. **The branch** — defaults to the branch `ePHEM-core` is on, since ePHEM repositories share branch names.
4. **How this machine reaches it:**
   - **A deploy key made for this repository** (default on a server). A GitHub deploy key opens exactly one repository, so each private repository gets its own key (`~/.ssh/ephem_addons_<name>`) and its own ssh alias. The menu prints the public key; add it under the repository's **Settings → Deploy keys**, or email it to `ephem@pheoc.com` for an ePHEM repository, then run the same menu item again with the same repository and folder name: the key is kept and reused.
   - **Your own SSH key** (default in developer mode): the key `ssh -T git@github.com` uses.
   - **No key**: the repository is public and is cloned over HTTPS.

After the clone the menu rewrites `addons_path` and offers a restart or module update. The new modules appear in **Apps → Update Apps List**. The same menu pulls every source at once, works on one source (pull, switch branch, status), removes a source, or renames one. Routine updates (`scripts/update-modules.sh`, the "update every module" items) cover every module of an added source whatever its name; only `ePHEM-core` is kept to its `eoc_*`, `ephem_*` and `cmp_*` modules. Renaming `ePHEM-core` records the new name as `EPHEM_CORE_NAME` in `.env` (and renames it in every instance folder in multi-instance mode).

> **Updating from the earlier layout:** installs made before this change had the ePHEM clone *as* the mounted folder (`custom-addons/`, or `odcaN/` itself). The next `bash setup.sh` (or the Addons menu item) renames `custom-addons/` to `addons/`, moves the clone one level down into `addons/ePHEM-core/` (`odcaN/ePHEM-core/` per instance), rewrites `addons_path`, and recreates the Odoo container so it sees the new place. Nothing is deleted; databases, filestores and uncommitted work are untouched. Re-open `addons/` (or `odcaN/`) in PyCharm afterwards and let it re-detect the git root.

---

## Adding Domains

Run multiple databases on the same server — for example production, training, and simulation. Each domain points to its own independent database.

| URL | Database |
|-----|----------|
| `ephem.health.gov.xx` | `ephem` |
| `training.health.gov.xx` | `training` |
| `simex.health.gov.xx` | `simex` |

**One-time: turn on domain → database routing.** Odoo only picks the
database from the domain if the filter is set. In `.env`:

```
ODOO_DBFILTER=^%d$
```

then apply it with `bash setup.sh`. `%d` is the first part of the domain
(`training` for `training.health.gov.xx`), and the `^…$` makes the match
exact — each domain serves only the database with exactly that name, so a
database called `train` can never answer for `training`. Two rules follow:
tenant domains must differ in their **first** label, and each database must
be named exactly that label (lowercase).

Before adding a domain, create a DNS A record pointing it to this server's IP.

**One certificate per domain.** Each domain gets its own Let's Encrypt
certificate and its own nginx server block, so adding or removing one never
touches the others — and a domain whose DNS record disappears cannot block
everybody else's renewal.

**With a certificate of your own** (a server Let's Encrypt cannot reach, or
your organisation's own authority): a domain your certificate covers is
added with it, and Let's Encrypt is not asked. For a domain it does not
cover, put its certificate in with
`bash scripts/own-cert.sh install NEW.DOMAIN FILES`, which adds the domain
too. See [A certificate of your own](#a-certificate-of-your-own).

**A domain is routing only.** Adding one creates no database: it points at a
database named after its first label, which you restore, duplicate or create
when you are ready.

**The easy way — the production menu:**

```bash
bash manage.sh      # w (Web access), then
                    #   a   Add domain(s), space-separated for several
                    #   r   Remove domain(s), space-separated for several
                    #   c   Split a shared certificate into one per domain
                    #   o   Your own certificate: put in, renew, remove
```

**Manual steps** (what the menu runs for you):

**Add domains** (one or many, space-separated):

```bash
bash scripts/add-domain.sh training.health.gov.xx
bash scripts/add-domain.sh training.health.gov.xx simex.health.gov.xx
```

**Remove domains** (one or many) — deletes the nginx block and the
Let's Encrypt certificate, keeps the database and filestore (a certificate
of your own stays on the server):

```bash
bash scripts/remove-domain.sh training.health.gov.xx simex.health.gov.xx
```

**Put a database behind the domain**: `bash manage.sh`, then `d` (Databases
and backups):

* `r` Restore a backup: a snapshot, or a tenant migrated off a VM
* `d` Duplicate: a copy of an existing tenant
* `n` New empty database: a fresh one (login admin with a random password shown once, no demo data)

All three work with the web database manager disabled, which is where it
should stay on production. The database name must match the subdomain: for
`training.health.gov.xx`, name it `training`.

### Servers installed before per-domain certificates

Older installs have ONE certificate listing every domain (`certbot --expand`).
Removing a domain then means re-issuing for everyone, and one dead DNS record
breaks renewal for all of them on the same day. Migrate once:

```bash
bash manage.sh      # w (Web access), then c (Split a shared certificate)
# or: bash scripts/split-certs.sh
```

It issues the new certificates first, switches nginx over, and only then
retires the old shared certificate — nothing goes offline. `bash manage.sh`,
Web access (`w`), then `s` marks a shared certificate in yellow, so you can
see whether you still have one.

### Sites of other servers

With nginx run by setup (choice 1), this server holds the public address and
ports 80/443. Another application on the network (OpenHIM, a log viewer, a
dashboard) can be reached through the same nginx: a domain of its own, a
Let's Encrypt certificate of its own (or [your own](#a-certificate-of-your-own)
that covers it), and every request passed on to that machine.

```bash
bash manage.sh      # w (Web access), then e (Sites of other servers)
# or:
bash scripts/forward-site.sh add openhim.example.org http://10.0.0.19:9000
bash scripts/forward-site.sh add openhimlogs.example.org http://10.0.0.19:4000
bash scripts/forward-site.sh list
bash scripts/forward-site.sh remove openhimlogs.example.org
```

The domain must point at this server's public address, like any other.
Websockets, `Authorization` headers and the other application's own login
prompts and error pages pass unchanged. There is no rate limit on these
sites (they are often APIs that other systems call many times a second), and
of ePHEM's security headers only HSTS is added: the others are that
application's to send. Port 80 sends each to HTTPS.

The list is kept in `.env` as `NGINX_FORWARDS`, so adding or removing an
ePHEM domain or changing any nginx setting writes these sites again. The
address must be an IPv4 one: nginx looks a name up once, when it starts, and
a name that does not resolve then would keep nginx down, and ePHEM with it.
For a service on this server itself, give its LAN address, not 127.0.0.1
(that is nginx's own container). These sites need ePHEM to have an HTTPS
domain: without one they are off and come back with it.

---

## Duplicating Databases

Create identical copies of a configured database — useful for training rooms where each group gets their own environment.

**Example: 6 training environments:**

```bash
# 1. Add all domains
bash scripts/add-domain.sh training-01.pheoc.com training-02.pheoc.com training-03.pheoc.com training-04.pheoc.com training-05.pheoc.com training-06.pheoc.com

# 2. Create the first database, then set it up at https://training-01.pheoc.com
#    bash manage.sh, d (Databases and backups), then n (New empty database)   (name it training-01)

# 3. Duplicate to all others
bash scripts/duplicate-db.sh training-01 training-02 training-03 training-04 training-05 training-06
```

All 6 databases are identical and completely independent.

---

## Updating ePHEM

Re-running `bash setup.sh` is the recommended way to update — it checks for addon and image updates and prompts you before pulling anything.

### Update via setup.sh (recommended)

```bash
bash setup.sh
```

The script will:
- Check every source in `addons/` (`ePHEM-core` and any repository added next to it) for new commits and ask if you want to pull
- Ask if you want to check for a newer Docker image
- Warn you clearly if an addon update requires running `bash scripts/update-modules.sh`

### Update Deployment Scripts

When this repo itself has changes (new scripts, config improvements):

```bash
git pull
bash setup.sh
```

The menu says when there is something to pull: `bash manage.sh` looks at this folder's origin at most once a day, in the background, and shows one line on its first screen when a newer version of these scripts is out (`EPHEM_UPDATE_CHECK=0` in `.env` turns the look off; nothing is ever pulled by itself).

Some updates need a step or two more on an existing server. Those are written up, newest first, in [UPDATING.md](UPDATING.md); the newest is the opt in local basemap (September 2026), and the one before it the move to the `addons/ePHEM-core/` layout.

> `git pull` on this repo never overwrites `.env`, `nginx/active.conf`, `odoo.conf`, or `docker-compose.override.yml`.

### Update Odoo Base Image Manually

ePHEM runs two images released under the same version number: the app image
(`borrs/ephem`) and the office converter (`borrs/ephem-office`, LibreOffice for
ePHEM AI's old Office files, on an internal network with no route out). One
pull takes both; `up -d` recreates both containers. With the converter not
installed (`OFFICE_CONVERTER=0`) `up -d` leaves it out, but a plain
`docker compose pull` still downloads its image; the app image update in
`bash manage.sh` (`u`, then `i`) pulls only what runs.

```bash
bash scripts/backup.sh
docker compose pull
docker compose up -d
```

A production server stays on one release: `bash setup.sh` asks once and
pins the release the server runs (`EPHEM_IMAGE_TAG=1.0.5` in `.env`), so a
download never moves it to a newer one by itself. To update, give the new
version in `bash manage.sh` (`u`, then `i`), which also checks that the
office image exists for it.

### Update Odoo Modules Across All Databases

After pulling addon updates, tell Odoo about the changes:

```bash
bash scripts/update-modules.sh --auto
```

Or for a specific database:

```bash
bash scripts/update-modules.sh --auto --db your-database-name
```

The run ends with a report that says whether the update was successful: the result, time and number of modules of every database, and for each one that failed the error, the module and the command that runs it again. Errors Odoo logged while the update still went through are only noted, as are modules left waiting. It is kept in `logs/update_DATE_TIME/`, as `report.txt`, next to one full log per database (`DATABASE.log`) and, only for a database with errors, those errors alone (`DATABASE.errors.log`). Logs older than a week are compressed, never deleted (`zless`, `zgrep` read them).

---

## Backups

Two different jobs, both writing into `backups/`:

| | Whole-server backup | Per-database snapshot |
|---|---|---|
| Run it | `bash scripts/backup.sh` (menu: `d`, then `a`) | `bash manage.sh`, `d`, then `s` |
| Covers | every database + the whole filestore | one database + its filestore |
| Output | flat files, optionally one encrypted `.age` | a folder per snapshot |
| Retention | by age, `BACKUP_KEEP_DAYS` (default 14 days) | by count, `SNAPSHOT_KEEP` (default newest 10 per database) |
| Restore | from the menu, `d`, then `r` (or by hand, below) | from the menu, `d`, then `r` |

Use the first for cron and disaster recovery, the second before you touch a
single tenant. The two retentions never collide: `backup.sh` only sweeps flat
files at the top level, and snapshot pruning only removes folders whose
`manifest` names the database just snapshotted — so anything hand-made, or
copied in from another server, is left alone.

### Snapshot layout

```
backups/ephem_2_20260822_004512/
├── database.sql.gz     pg_dump of that one database, gzipped
├── filestore.tar.gz    filestore/<database>/, gzipped
└── manifest            database= created= db_dump= filestore= host=
```

Restore reads the database name from `manifest`, never by splitting the folder
name — database names contain underscores, so `ephem_2_20260822_004512` cannot
be cut back into name and timestamp reliably.

**Restores are a move, not a copy.** The database keeps its original
`database.uuid` and everything inside it — scheduled actions, outgoing mail
servers, payment credentials — exactly like choosing "this database is a move"
in Odoo's own restore dialog. If the source server still runs that tenant,
shut it down first, or both will act as the same database.

**The logins come with it.** A database from a developer's machine often
still has `admin` with the password `admin`. On a server, restore tries
the passwords everybody knows on the users of what it has just restored
(the login itself, `admin`, and a few more for administrators) and warns
of each login that opens. The Security check (`v`, then `c`) does the same
for every database whenever you run it. Neither changes a password: give
such a login a new one in Odoo (Settings, Users, the user, Action, Change
Password).

**Migrating a tenant between servers:** copy the snapshot folder to the new
server. Land it in `backups/` and it shows up in the Restore list on its own;
put it anywhere else and paste its path at the same prompt. That prompt also
accepts a folder of loose dumps or a single `.sql.gz`, so the flat files from
`scripts/backup.sh` and older hand-made dumps can be restored this way too.

### Migrating off a classic (non-Docker) Odoo server

`scripts/vm-snapshot.sh` produces the same snapshot folder on a VM install, so
a tenant can move onto this server without any manual `pg_dump`/`psql` work.
Copy the one file over and run it:

```bash
scp scripts/vm-snapshot.sh you@vm:~/
ssh you@vm 'sudo bash vm-snapshot.sh'
```

It asks for the PostgreSQL host, port, user and password (empty is fine where
the VM uses peer/trust auth), and the filestore folder — reading `data_dir`
out of the VM's `odoo.conf` to offer the right default. Then it lists the
databases, dumps the one you pick, archives its filestore, and writes
`/home/ephem-snapshots/<database>_<timestamp>/`.

It picks a `pg_dump` matching the server's major version rather than whatever
is first on `PATH`, because an older `pg_dump` refuses to dump a newer server —
the usual failure on a VM with several clusters installed. It also refuses to
write a snapshot of a database with no `ir_module_module` table, which catches
dumping the wrong database by name.

When it finishes it prints the exact `scp`/`rsync` commands to move the folder
straight to production, or via your desktop (Windows `cmd`/PowerShell paths
included), and the menu path to restore it. The snapshot is written mode 700
and holds patient data in the clear, so copy it as the user that wrote it and
delete it from both machines once the tenant is up.

```bash
bash scripts/backup.sh
```

**Automatic daily backups:**

```bash
crontab -e
```

Add (replace `YOUR_USERNAME` and the path to match your setup):

```
0 2 * * * /home/YOUR_USERNAME/ephem-deploy/scripts/backup.sh >> /home/YOUR_USERNAME/ephem-deploy/backups/backup.log 2>&1
```

Backups older than 14 days are deleted automatically (`BACKUP_KEEP_DAYS` in `.env` changes this).

**Encrypt your backups (production servers should).** Database dumps contain
health data; encrypted snapshots can be stored anywhere safely. One-time setup:

```bash
# On your ADMIN machine (NOT the server):
age-keygen -o ephem-backup-key.txt        # keep this private key file in a vault
# On the server: sudo apt install -y age, then put the public "age1..." key
# in .env:   BACKUP_AGE_RECIPIENT=age1...
```

From then on each run produces a single encrypted `backups/TIMESTAMP.tar.age`
instead of plain files, and any failed run cleans up after itself.

Look at the key before you paste it. Which kind `age-keygen` makes depends
on the age of your admin machine (`age --version`): up to 1.3 a classic key
(`age1...`, one short line), from 1.4 on a post-quantum one (`age1pq1...`,
one very long line), and the age Ubuntu installs on the server refuses the
second kind. Either read the next paragraph, or make a classic key on
purpose: `age-keygen -pq=false -o ephem-backup-key.txt` (age 1.4 or later).

**A post-quantum key.** age has two kinds of keys. The classic kind
(`age1...`, one short line) works with the age Ubuntu installs. A backup
encrypted to it is closed today, but somebody who kept a copy could open it
once a quantum computer exists. It also rests on one 256-bit curve (X25519)
and nothing else, and those curves are what the advisories of December 2026
ask to leave (HARDENING.md, section 5f), so the Security check warns of
such a key. The post-quantum kind (`age1pq1...`, one line of about 2000
characters) closes both:

```bash
# On your ADMIN machine, with age 1.3 or later (check: age --version):
age-keygen -pq -o ephem-backup-key.txt     # keep this private key file in a vault
                                           # (from age 1.4 on, -pq is what age-keygen does anyway)
age-keygen -y ephem-backup-key.txt         # prints the public key again: one very long line
```

Put that line in `.env` as `BACKUP_AGE_RECIPIENT=`, whole and on one line.
Before you do:

- **The server needs age 1.3 or later**, and so does every machine a backup
  is opened on. Ubuntu's own package is older (1.1 on 24.04, 1.2 on 26.04)
  and refuses such a key. Install a current age from its authors (the
  pre-built binaries, <https://github.com/FiloSottile/age#installation>) and
  put `age` and `age-keygen` in `/usr/local/bin`. The scripts use the
  newest age they find there or on the PATH, also when cron starts them.
- **A key the server cannot use is found at once.** `scripts/backup.sh`
  tries the key before it dumps anything, and stops with the reason when
  the server's age refuses it. The Security check (`bash manage.sh`, `v`,
  then `c`) says the same, before the night does.
- **Keep the old private key.** Backups made before the change open only
  with it. A backup cannot be encrypted to both kinds of key at once.
- A key that starts with `age1pq1` is a post-quantum one, whatever command
  made it. Files of the two kinds open across versions: what age 1.4 wrote
  to a classic key opens with an old age, and what 1.3 wrote to a
  post-quantum key opens with 1.4.
- An age 1.4 or later on the server writes one warning line into the backup
  log each night while the key is a classic one ("could be decrypted by a
  future quantum computer"). The backup is made all the same.

**Know when backups stop working.** Create a free check at
[healthchecks.io](https://healthchecks.io) (or your own Uptime Kuma) and set
`BACKUP_PING_URL=` in `.env`. The script pings it only after a fully
successful backup, so you get an alert when backups quietly break — which is
the most common way backups are lost.

> **Important:** Copy backups off the server regularly (e.g. with rclone —
> there is a ready-made hook in `scripts/backup.sh`). Local backups are lost
> if the server fails.

**Restore from backup:**

```bash
bash manage.sh      # d (Databases and backups), then r (Restore a backup)
```

One list covers everything this server can restore, newest first — snapshot
folders, the flat dumps from `scripts/backup.sh`, and encrypted `.tar.age`
runs, each as one row per database. Pick a number, confirm the target name,
done: it creates the database, loads the dump, unpacks the right database's
directory out of the filestore archive, and verifies the result before
reporting success. Restoring over something that already exists demands the
same three warnings a delete does, including typing the database name back.

Encrypted runs prompt for the private key from your vault, decrypt to a
staging directory, and delete the decrypted files on every exit path —
including a cancel part-way through.

To do it by hand instead:

```bash
# Encrypted snapshot? Unpack it first (needs the private key from your vault):
age -d -i ephem-backup-key.txt backups/TIMESTAMP.tar.age | tar -x
# ...this yields the DBNAME_TIMESTAMP.sql.gz / filestore_*.tar.gz files below.

docker compose stop odoo
gunzip < backups/DBNAME_TIMESTAMP.sql.gz | docker compose exec -T db psql -U odoo -d DBNAME
docker compose start odoo
```

---

## Day-to-Day Commands

Run from inside the `ephem-deploy` folder.

**Start with the menu — it wraps all of the below and adapts to the mode
setup.sh left this checkout in (`EPHEM_MODE` in `.env`):**

```bash
bash manage.sh
```

On a **server** it is the production menu. The home screen lists the
repositories with their branch and state, and every action is a letter:

| Letter | Screen |
|---|---|
| `u` | Update: guided (app image, code, modules), or one step |
| `r`, `o`, `l` | Restart, stop, start (Odoo, nginx, everything); restart Odoo only; follow the log |
| `s`, `p`, `c`, `f`, `+`, `n`, `k` | Repositories: switch a branch, pull, local changes, fetch, add, rename, remove |
| `d` | Databases and backups: snapshot, duplicate, delete, new, restore, back up everything |
| `w` | Web access: domains and certificates, upload limit, RPC endpoints, database routing, database manager |
| `m` | Maintenance: workers and scheduled jobs, document converter, local basemap, automatic updates of the server |
| `v` | Status and checks: containers, doctor, security check |
| `h` | Help |

Enter or `b` goes back one level and `x` leaves from anywhere.

### The menu in developer mode

In demo, developer and multi-instance developer mode the same command shows
the developer menu. With several instances, a number opens one of them:

```bash
bash manage.sh        # the home screen: every instance and its repositories
bash manage.sh 2      # straight into instance 2 (odca2 / ephem_2 / :8020)
```

```
  ePHEM developer menu
  developer, multi-instance, fetched 1 min ago

 ┌─────┬────────────────┬────────────┬─────────┬────────────┐
 │ No. │ Where          │ Branch     │ State   │ Origin     │
 ├─────┼────────────────┼────────────┼─────────┼────────────┤
 │ 1   │ odca1  :8010   │            │ running │            │
 │ 1.1 │ └ ePHEM-core   │ 18_ephem_2 │ clean   │ up to date │
 │ 2   │ odca2  :8020   │            │ running │            │
 │ 2.1 │ ├ ePHEM-core   │ 18_ephem_2 │ clean   │ 2 behind   │
 │ 2.2 │ └ ephem_uganda │ main       │ clean   │ up to date │
 └─────┴────────────────┴────────────┴─────────┴────────────┘

  Repositories and branches
    s       Switch a branch
    p       Pull the latest code
    c       Show local changes
    f       Fetch from origin
    +       Add a repository
    n       Rename a repository
    k       Remove a repository

  Run
    r       Restart and follow the log
    o       Restart only
    l       Follow the log
    t       Start or stop
    u       Update modules
    i       Install a module

  More
    d       Databases and backups: duplicate, restore, create, delete
    m       Maintenance
    v       Status and checks
    h       Help
    x       Exit
```

Numbers are places and letters are actions. Type a letter and the menu asks
where; type a number to open that instance or repository; or put both on one
line once you know them: `s 2.1` switches the branch of repository 2.1, `r 2`
restarts instance 2 and follows its log, `p a` pulls everything. Enter or `b`
goes back one level, `x` leaves from anywhere, `h` lists the rest.

Everything acts on the instance you named: its addons folder is `odcaN/`, a
module update runs against `ephem_N` through that instance's container, and a
snapshot of `ephem_N` takes the filestore from **that instance's data volume**
(`odoo-data-N`). The screens read only this machine: the Origin column is what
a clone knew at its last fetch, and the passphrase of an SSH key is asked
right before the first command that needs the network. Maintenance (`m`)
holds the stack (recreate, stop, change the roster, full reset), the app
image and the local basemap. The production-only screens (Web access, the
security check, the server's automatic updates) are not shown.

The numbered menu this one replaced still opens with `bash old_manage.sh`.
Keep that file: `manage.sh` is the navigation and loads the work itself
(restore, clone, nginx, certificates) from it.

The mode itself is written by `setup.sh` at the end of every run (and by
`scripts/dev-instances.sh up`), so re-running setup defaults to what the
checkout already is. A checkout set up before `EPHEM_MODE` existed is
recognised from its files, and the menu offers to record it.

| What you want to do | Command |
|---------------------|---------|
| Open the menu (production or developer, by mode) | `bash manage.sh`, or `bash manage.sh 2` to pin instance 2 |
| Start the system | `docker compose up -d` |
| Stop the system | `docker compose down` |
| Start / stop / restart Odoo | `bash manage.sh`, then `r`, or `docker compose restart odoo` |
| Restart nginx (renewed certificate, config edit) | `bash manage.sh`, `r`, then 4, or `docker compose restart nginx` |
| Snapshot one database + filestore | `bash manage.sh`, `d`, then `s` |
| Restore a snapshot (or migrate one in) | `bash manage.sh`, `d`, then `r` |
| Delete a database + filestore | `bash manage.sh`, `d`, then `k` (snapshots first, then three warnings) |
| Open / block the RPC endpoints (`/xmlrpc`, `/jsonrpc`), per domain or server-wide | `bash manage.sh`, `w`, then `p` (sets `NGINX_RPC_OPEN` / `NGINX_RPC_ALLOW` in `.env`) |
| Draw the maps from a basemap file on this server (a country or WHO region, works offline) | `bash manage.sh`, `m`, then `g` |
| Automatic security updates of the server, and the time it restarts when one needs it | `bash manage.sh`, `m`, then `a`, or `bash scripts/host-updates.sh apply` |
| Restart Odoo + follow colored logs | `bash scripts/dev-logs.sh` |
| Restart everything | `docker compose restart` |
| Check status | `docker compose ps` |
| View Odoo logs | `docker compose logs -f odoo` |
| Run a backup | `bash scripts/backup.sh` |
| Add domain(s) | `bash manage.sh`, `w`, then `a`, or `bash scripts/add-domain.sh new.domain.com other.domain.com` |
| Remove domain(s) | `bash manage.sh`, `w`, then `r`, or `bash scripts/remove-domain.sh old.domain.com` |
| One certificate per domain (migrate) | `bash manage.sh`, `w`, then `c`, or `bash scripts/split-certs.sh` |
| After a `git pull`: apply what these scripts changed for a server set up before. Numbered setup updates, lowest first; the first one brings encryption up to date (nginx, its config, the renewal, certificate keys) with no restart of Odoo | `bash manage.sh`, `u`, then `s`, or `bash scripts/server-update.sh` (`--check` only looks) |
| The key of each certificate, and a P-384 key for the Let's Encrypt ones still on P-256 | `bash scripts/rekey-certs.sh --list`, then `bash scripts/rekey-certs.sh` |
| HTTPS with your own certificate (no Let's Encrypt): put in, renew, remove | `bash manage.sh`, `w`, then `o`, or `bash scripts/own-cert.sh install DOMAIN FILES` |
| Create an empty database | `bash manage.sh`, `d`, then `n` |
| Duplicate a database | `bash manage.sh`, `d`, then `d`, or `bash scripts/duplicate-db.sh source target1 target2` |
| Snapshot a tenant on a non-Docker VM | `bash scripts/vm-snapshot.sh` (on the VM) |
| Update modules | `bash scripts/update-modules.sh` (multi-instance: `--instance 2`, acts on `ephem_2` with `odca2/`) |
| Download the ePHEM modules once the deploy key has access | `bash scripts/clone-addons.sh` |
| Re-run setup | `bash setup.sh` |

> Press `Ctrl+C` to stop watching logs.

---

## Troubleshooting

### Nothing loads in the browser

```bash
docker compose ps
docker compose up -d
```

### Odoo errors or blank pages

```bash
docker compose logs --tail=30 odoo
```

### Permission denied connecting to Docker

This means your user isn't in the `docker` group yet, or the session hasn't reloaded since it was added. Run:

```bash
sudo usermod -aG docker $USER
```

Then **log out and log back in completely** — not just a new terminal, a full desktop or SSH logout. Running processes (including PyCharm) inherit group memberships from the login session and won't see the change until you re-login.

After logging back in, verify:

```bash
groups   # should now include: docker
```

Then run `bash setup.sh` again.

> **Why doesn't `newgrp docker` work?** `newgrp` only applies to the current terminal. PyCharm and other GUI apps launched from the desktop still run without the `docker` group until you do a full logout.

### SSL certificate fails

Make sure ports 80 and 443 are open and your domain's DNS points to the server.

> **Note:** ports published by Docker (80/443 here) bypass ufw entirely — ufw
> rules neither open nor close them, so `sudo ufw allow 80` changes nothing
> for this stack. If the ports don't answer, the block is almost always your
> **hosting provider's** firewall (DigitalOcean, AWS, etc. have separate
> security-group settings). See [HARDENING.md](HARDENING.md) for what the
> ufw/Docker interaction means for server security.

Then retry:

```bash
bash scripts/ssl-setup.sh yourdomain.com your@email.com
```

Let's Encrypt checks the domain by connecting to the server from the
internet. A server on an internal network, or behind a firewall that will
not be opened, can never pass that check: use
[a certificate of your own](#a-certificate-of-your-own) there.

### My own certificate is refused, or browsers warn

`bash scripts/own-cert.sh check FILES` says what is wrong with the files,
and changes nothing. The usual causes:

| What it says | What to do |
|---|---|
| The key is locked with a passphrase | `openssl pkey -in locked.key -out key-open.pem`, then give `key-open.pem` |
| The key does not belong to any certificate in these files | The key must be the one made with the request for *this* certificate. A renewal made with a new request has a new key |
| The certificate is not for the domain | It lists other names. A star covers one level only: `*.health.gov.xx` covers `ephem.health.gov.xx`, not `health.gov.xx` and not `a.b.health.gov.xx` |
| The certificate names no site | It has no "subject alternative name". Ask the authority for one that lists the domain |
| Only the certificate itself was given (a remark, not a refusal) | Add the authority's chain file. Without it a desktop browser often still works while a phone does not |
| It comes from an authority browsers do not know (a remark) | Your IT installs that authority's root certificate on the users' computers. Nothing on the server can replace that |

### New domain shows wrong database

Make sure `ODOO_DBFILTER=%d` is set in `.env` and database names match subdomains exactly, then:

```bash
bash setup.sh
```

### 502 Bad Gateway right after an update

Odoo is running, nginx is not reaching it. nginx resolves the Odoo container's address once, when it starts, and a recreated Odoo container (new image, changed mount, hardening) has a new address. Restart nginx, about a second offline:

```bash
docker compose restart nginx
```

`setup.sh` and the app image update in `manage.sh` do this by themselves when they recreated the container; anything done by hand with `docker compose up -d` needs the command above.

### Custom modules not appearing

```bash
chmod -R 755 addons/
docker compose restart odoo
```

If a module was moved, renamed or deleted by hand, `odoo.conf` may still list a folder that is gone and Odoo refuses to start (`addons-path: no such directory`). `bash setup.sh` rewrites the addons path from what is on disk, and `bash manage.sh` does so whenever a repository is added, renamed or removed.

Go to **Apps → Update Apps List**.

### Clone failed: `chmod on ... config.lock failed: Operation not permitted`

The repo is on a Windows drive (its path starts with `/mnt/c`, `/mnt/d`, ...), where git cannot set file permissions. The deploy key is not the problem: "Access granted" just above the error means GitHub accepted it. Move the repo to the Ubuntu home folder: run `bash setup.sh` in the old folder and it prints the commands (stop ePHEM there, clone again under `~`, copy `.env` across). The deploy key lives in `~/.ssh` and keeps working, so there is no need to send it again.

### Start completely fresh

> **Warning:** Deletes ALL data.

```bash
docker compose down -v
rm -f nginx/active.conf docker-compose.override.yml
bash setup.sh
```

---

## Uninstalling ePHEM

```bash
cd ephem-deploy
docker compose down -v
docker rmi borrs/ephem:latest borrs/ephem-office:latest nginx:alpine postgres:16-alpine certbot/certbot
cd ..
rm -rf ephem-deploy
```

**Also remove Docker (Linux):**

```bash
sudo apt remove -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
```

**Mac:** Docker Desktop → Settings → Uninstall.

**Windows:** Windows Settings → Apps → Docker Desktop → Uninstall.

---

## File Structure

```
ephem-deploy/
│
├── docker-compose.yml              ← Container definitions (production)
├── docker-compose.override.yml     ← Local overrides (generated by setup.sh, not committed)
├── .env.example                    ← Settings template
├── .env                            ← Your settings (never committed)
├── odoo.conf                       ← Odoo config (generated by setup.sh)
├── setup.sh                        ← Main setup script — run this for installs and updates
├── manage.sh                       ← Day-to-day menu: production items in server mode, developer items in dev modes
├── old_manage.sh                   ← The numbered menu it replaced; manage.sh loads its functions, keep it
│
├── nginx/
│   ├── default.conf                ← HTTP-only template (in Git, never modified)
│   └── active.conf                 ← Active NGINX config (created by scripts)
│
├── db-init/
│   └── 01-app-role.sh              ← Creates the unprivileged DB role on first start
├── db-config/
│   └── pg_hba.conf                 ← Database login rules: the superuser never logs in over the network
├── db-client/
│   └── ca.crt                      ← Database on another server only: the certificate authority that server is checked against (put there by setup.sh, not committed)
├── office-gate/
│   └── nginx.conf                  ← The relay between Odoo and the office converter (POST /convert and /health only)
│
├── addons/                         ← the folder mounted into Odoo (read-only in server/demo, read-write in developer mode)
│   ├── ePHEM-core/                 ← ePHEM modules (private repo, cloned by setup.sh)
│   └── <other>/                    ← any repository added from manage.sh (+), one folder each
│
├── scripts/
│   ├── macos/                      ← Native developer setup on macOS (install.sh, dev.sh): docs/macos-native-dev.md
│   ├── ssl-setup.sh                ← Set up HTTPS with Let's Encrypt
│   ├── own-cert.sh                 ← HTTPS with a certificate of your own, where Let's Encrypt cannot be used: install, renew, check, list, remove
│   ├── own-cert-check.py           ← Reads and checks the files of such a certificate (run inside the certbot container by own-cert.sh)
│   ├── test-own-cert.sh            ← Developer machine: tests of the above with a throwaway authority, a real nginx and a client that checks the chain
│   ├── add-domain.sh               ← Add domains (one certificate each)
│   ├── remove-domain.sh            ← Stop serving domains, delete their Let's Encrypt certificates
│   ├── split-certs.sh              ← Split one shared certificate into one per domain
│   ├── rekey-certs.sh              ← The key of each certificate; a P-384 key for the Let's Encrypt ones still on P-256 (HARDENING.md, section 5f)
│   ├── test-cert-keys.sh           ← Developer machine: tests of the above and of the renewal loop, with the real certbot and a throwaway authority
│   ├── server-update.sh            ← After a git pull: applies the setup updates this server has not applied yet, lowest number first, and records the version in .env (EPHEM_SETUP_VERSION); manage.sh, u, then s
│   ├── updates/                    ← The setup updates, one numbered file each (001-encryption.sh); the newest number is the setup version of these scripts
│   ├── encryption-update.sh        ← Update 1 at work: what on this server is still from before (nginx, its config, the renewal, certificate keys), applied in one go
│   ├── test-server-update.sh       ← Developer machine: tests of the setup version, the order of updates and the menu's lines (no Docker)
│   ├── test-encryption-update.sh   ← Developer machine: tests of update 1 on a throwaway stack as a server set up before has it
│   ├── nginx-lib.sh                ← Shared nginx/certificate helpers used by the above
│   ├── stack-lib.sh                ← Shared mode/instance helpers: EPHEM_MODE, compose files, filestore volumes
│   ├── ssh-hostkeys-lib.sh         ← Trusts GitHub's SSH host keys only when they match GitHub's published fingerprints; finds the way that answers (port 22, or port 443)
│   ├── duplicate-db.sh             ← Copy a database (for training environments)
│   ├── update-modules.sh           ← Update Odoo modules across databases after addon changes
│   ├── dev-logs.sh                  ← Restart Odoo + follow colored logs (PyCharm run config)
│   ├── backup.sh                   ← Backup databases and filestore (age-encrypted)
│   ├── vm-snapshot.sh              ← Snapshot a tenant off a classic (non-Docker) Odoo VM
│   ├── harden-db-role.sh           ← Check/demote the app DB role (run by setup.sh)
│   ├── weak-logins.py              ← Restore and Security check: tries the passwords everybody knows on a database's users (runs inside the Odoo container)
│   ├── test-signin.sh              ← Developer machine: tests of the above against a real Odoo database in throwaway containers
│   ├── external-db.sh              ← Database on another server: check it (and the chat path), print the request page for its administrator
│   ├── external-db-check.py        ← The check itself, run inside a throwaway Odoo container
│   ├── db-cert-expiry.py           ← Reads the day that server's certificate ends (for the warning in the menu and in the backup log)
│   ├── test-external-db.sh         ← Developer machine: tests of the above against a throwaway PostgreSQL with TLS
│   ├── migrate-db-cluster.sh       ← One-time cluster rebuild for pre-Aug-2026 installs
│   ├── clone-addons.sh             ← Server and demo: download the ePHEM modules once the deploy key has access, restart Odoo (asks nothing)
│   ├── test-clone-addons.sh        ← Developer machine: tests of the above against stand-ins for GitHub and Docker
│   └── request-addons-access.sh    ← Generate a deploy key manually
│
├── backups/                        ← Backup files (auto-created)
└── logs/                           ← Module updates: a folder per run, with report.txt and one log per database (auto-created)
```

---

## Security Notes

**Built-in (server mode):**

- PostgreSQL and Odoo are not exposed to the internet, only NGINX is, and
  the containers are kept apart on separate Docker networks, so one that is
  taken over finds only what it needs:

  ```
  internet ─▶ nginx ──edge──▶ Odoo ──ephem-internal──▶ database
                               │
                               └─office-link─▶ office gate ─office-only─▶ office converter
                                  (no route out)              (no route out)
  ```

  nginx shares a network with Odoo and nothing else; the database only with
  Odoo; certbot has a network of its own; the office converter (LibreOffice,
  the part that opens uploaded files) shares nothing with Odoo at all. Odoo
  opens a connection to the gate for each conversion and the converted file
  comes back on that same connection; the converter never opens one toward
  Odoo, and has no network path to it.
- The app's database role has no superuser rights — a compromised addon
  cannot read or drop other databases (automatic on new installs; on
  servers installed before August 2026, `setup.sh` detects it and points
  to the one-time `scripts/migrate-db-cluster.sh` migration). The cluster
  superuser has a password of its own and cannot log in over the network at
  all (`db-config/pg_hba.conf`)
- With the database on another server (`SERVER_DATABASE=external`): by
  default every connection is TLS with that server's certificate checked
  against `db-client/ca.crt` (a weaker protection has to be chosen on
  purpose in setup, and is named at every check), the role is refused if it
  is an administrator there,
  Odoo starts only after `scripts/external-db.sh` has checked that server,
  and ePHEM lists, backs up and deletes only the databases its own role
  owns. See [Where the database is](#where-the-database-is).
- Secrets: `.env` is readable by its owner only, `setup.sh` generates long
  random passwords on request, and `odoo.conf` holds the Odoo master
  password as a hash. `backups/` is closed to other users.
- The HTTPS side answers only for your domains: a connection by IP address
  or with an unknown name is refused before any certificate is shown, and a
  forged `Host` header never reaches Odoo
- `/xmlrpc` and `/jsonrpc` are blocked at NGINX — they are the main
  credential-stuffing target and the web client doesn't use them. When an
  integration or import has to call in, open them for that tenant only
  (`bash manage.sh`, `w`, then `p`, per domain) or allow-list the caller's
  address server-wide; both live in `.env` (`NGINX_RPC_OPEN`,
  `NGINX_RPC_ALLOW`), never in `nginx/active.conf`, which is regenerated
- Login attempts are throttled (POST-only, so normal page loads are never
  limited), and the database manager page is rate-limited separately
- A login that opens with a password everybody knows (`admin` with the
  password `admin`, in a database restored from a developer's machine) is
  looked for by the restore and by the Security check, which warn of it
  and change nothing. The check also says, for each database, whether
  new passwords have a minimum length and which administrators sign in
  without a second factor (HARDENING.md, section 5)
- All traffic encrypted with HTTPS (TLS 1.2 and 1.3, forward secrecy and
  AEAD ciphers only), security headers on every response, the login session
  cookie is always `Secure` and `HttpOnly`, Let's Encrypt certificates
  renew automatically
- A certificate of your own (where Let's Encrypt cannot be used) is checked
  before it is put in, its key is kept readable by root only, and ePHEM
  warns from 30 days before it ends: renewing it is yours
- Post-quantum key exchange for HTTPS (`X25519MLKEM768`): traffic somebody
  records today stays closed to them when they have a quantum computer
  later. Current browsers use it. It is on when the server's nginx knows it
  (OpenSSL 3.5 or later; the Security check says which this server is).
  With a proxy on another machine, that machine's OpenSSL decides. Not
  post-quantum: the certificates themselves (no public authority issues
  such ones yet), the connection to a database on another server, and
  backups unless their key is of that kind ([Backups](#backups)). The whole
  picture: HARDENING.md, section 5f
- The 256-bit elliptic curves (P-256, X25519, Ed25519), which the
  advisories of December 2026 ask to leave, are used only where nothing
  else is possible: a client without the post-quantum key exchange is given
  P-384 and falls back to a 256-bit curve only when it knows no other,
  Let's Encrypt certificates get a P-384 key (`bash scripts/rekey-certs.sh`
  moves the ones made before), and new deploy keys are RSA 4096. The
  Security check names what is left on such a curve: a certificate, or a
  classic backup key
- A server set up before an update of these scripts keeps the encryption
  it had until it is applied. The server has a setup version, the scripts
  have theirs; the first screen of `bash manage.sh` says after a
  `git pull` when the two differ, and one option brings nginx, its config,
  the renewal and the certificates up to date, with no restart of Odoo:
  `u`, then `s`, or `bash scripts/server-update.sh`
- Containers run with dropped capabilities and `no-new-privileges`; the
  office converter and its gate also have a read only filesystem
- `bash manage.sh`, `v`, then `c` (Security check) shows every item above as it stands on
  this server

**Note:** Demo mode exposes Odoo directly on port 8069 without SSL or a reverse proxy — intentional for local/evaluation use, never for a public-facing server. Developer mode listens on every interface by default (`DEV_BIND_HOST=0.0.0.0` in `.env`) so phones and colleagues on the LAN can open it; set it to `127.0.0.1` for a local only setup.

**Required on production servers:** work through **[HARDENING.md](HARDENING.md)** once (SSH keys, automatic OS updates, the ufw/Docker interaction, encrypted off-site backups, 2FA, disabling the database manager). It takes about 20 minutes. Automatic OS updates, with a restart at a set time when one is needed, are offered by `bash setup.sh` on Debian and Ubuntu, and by `bash manage.sh`, `m`, then `a` (`scripts/host-updates.sh`).

---

## Need Help?

1. Check [Troubleshooting](#troubleshooting)
2. Run `docker compose logs` and share the output with the ePHEM team
3. Open an issue: [github.com/borse/ephem_deployment_docker/issues](https://github.com/borse/ephem_deployment_docker/issues)

> **Developers — need a branch your clone doesn't see?** See [Switching to a New Remote Branch](#switching-to-a-new-remote-branch).
