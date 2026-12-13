# Host Hardening for Production Servers

The containers protect what runs *inside* them. Everything on this page is
about the server they run on, which Docker cannot protect for you. Work
through it once when a server goes to production — about 20 minutes.

> Demo and developer setups on a laptop or office VM do not need this page.

---

## 1. Docker and your firewall — read this first

**Ports published by Docker bypass ufw.** Docker writes its own iptables
rules, so a container port published as `80:80` is reachable from the
internet even when `ufw status` shows nothing allowed. `ufw allow` /
`ufw deny` simply do not apply to Docker-published ports.

What this means in practice:

- The ports this stack publishes (80 and 443 on nginx) are **meant** to be
  public — that part is fine.
- **Never add extra `ports:` entries to `docker-compose.yml` on a server**
  (for example publishing 8069 "to test something"). That exposes raw Odoo
  to the internet and no firewall setting will save you. Developer and demo
  setups DO publish Odoo on every address of the machine, on purpose (a
  phone or a colleague on the same network opens it): they belong on a
  laptop or an office VM, never on a server. `DEV_BIND_HOST=127.0.0.1` in
  `.env` keeps a developer instance on the machine itself.
- **Direct access** (`SERVER_ACCESS=direct`) is the same raw Odoo, chosen on
  purpose: no HTTPS, no login throttle, RPC endpoints open. It is for a
  training or a temporary setup, not for real production. `setup.sh` asks
  which address of the server answers; give the one of the closed network or
  the VPN, not "every address", on a server that also has a public one.
- ufw still fully protects everything that is *not* Docker: use it for SSH.
- nginx is published on the server's **IPv4** addresses only. Docker cannot
  hand an IPv6 visitor's address to a container on an IPv4 network: it relays
  the connection itself, and nginx would see every IPv6 visitor as one
  address, sharing one login throttle. Do not add `[::]` ports for it.
- **Behind an nginx on another machine** (`SERVER_ACCESS=proxy`), Odoo is
  published on one LAN address, ports 8069 and 8072, for that nginx. setup.sh
  runs `scripts/proxy-firewall.sh apply`, which lets only `PROXY_FROM` reach
  them through Docker's `DOCKER-USER` chain, the one place Docker's own
  rules leave to you. Odoo trusts that nginx's forwarded headers there, so
  set `PROXY_FROM` as soon as the proxy's address is known (it may wait,
  `bash scripts/proxy-firewall.sh detect` finds it once the proxy is in use)
  and run `apply`; until then any machine that reaches the address can skip
  the proxy. The rules are put in before Docker starts and stay through a
  shutdown and a Docker restart, so there is no moment in which Odoo
  answers another machine. They also drop a connection sent for the
  container's own address through the server, which Docker before version
  28 lets through from a machine on the same network segment.
  setup.sh writes that proxy's config for nginx and for Apache
  (`nginx/proxy/`). The Apache one has **no login throttle and no flood
  limit**, because Apache ships no limit on requests per address: on the
  internet, add `mod_evasive`, `mod_qos` or fail2ban on that machine, or use
  nginx there.
- **Behind your own proxy on this same server** (`SERVER_ACCESS=proxy`,
  `PROXY_BIND_HOST=127.0.0.1`), Odoo is published on loopback only, which no
  other machine reaches: no `PROXY_FROM`, no firewall. That proxy is yours to
  keep up to date; the config setup writes for it carries the same
  protections as the one for another machine.
- **Sites of other servers** (`NGINX_FORWARDS`, `scripts/forward-site.sh`)
  pass through ePHEM's nginx with HSTS and nothing else of ePHEM's: no rate
  limit, no RPC or database manager rules. Their own application decides
  who gets in.
- **Keep Docker at version 28 or later.** Before it, such a machine reaches
  a published container port whatever address the port is published on: a
  port on `127.0.0.1`, on a VPN address (`DIRECT_BIND_HOST`) or behind the
  proxy firewall of an older ephem-deploy is open to the neighbours. The
  Security check names the version.

```bash
sudo apt install -y ufw
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw limit 22/tcp        # rate-limits SSH brute force at the kernel
sudo ufw enable
sudo ufw status verbose
```

(No rules for 80/443 are needed — Docker publishes them itself. If your
cloud provider has a security-group firewall, allow 22, 80, 443 there.)

## 2. SSH: keys only, no root login

> ⚠️ First make sure you can log in with an SSH **key** as a normal user
> with sudo rights, in a **second terminal**, before applying this — a
> password-only account gets locked out.

```bash
sudo tee /etc/ssh/sshd_config.d/99-hardening.conf > /dev/null <<'EOF'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
MaxAuthTries 3
EOF
sudo sshd -t && sudo systemctl reload ssh
```

Install fail2ban so repeated SSH failures get banned automatically:

```bash
sudo apt install -y fail2ban
sudo systemctl enable --now fail2ban
```

## 3. Automatic security updates

The app image is updated by the ePHEM team, but the host OS and Docker
itself are yours to patch. On Debian and Ubuntu, `bash setup.sh` (Server
deploy) asks about it and sets it up, and so does `bash manage.sh`,
Maintenance (m), then a; the same thing by hand:

```bash
bash scripts/host-updates.sh apply     # asks for sudo
bash scripts/host-updates.sh status    # what is in force, next run, last runs
```

What it does:

- The system's own updater (`unattended-upgrades`) installs the
  distribution's security updates every night, one hour before the restart
  time.
- When an update needs a restart (a new kernel), the server restarts at
  `HOST_REBOOT_TIME` (`.env`, 04:00 when empty, **on the server's clock**:
  a server on UTC restarts at 07:00 in a country at UTC+3, so pick the time
  with that in mind). Nights with nothing that needs it: no restart.
- A restart takes ePHEM down for about two minutes. Docker starts with the
  server and starts every container again, the certificate renewal
  (certbot) included. `bash manage.sh`, Status and checks (v), then c
  (Security check) shows whether any container would stay down.

Docker Engine installed from Docker's own repository is not part of those
updates: a new Docker restarts every container, so run that one yourself at
a chosen moment (`sudo apt update && sudo apt upgrade`).

`bash scripts/host-updates.sh remove` takes the two settings files out
again. On other distributions, turn on the system's own automatic updates.

## 4. Correct time

TLS certificates and two-factor codes both fail confusingly on a server
with wrong time:

```bash
timedatectl    # "NTP service: active" must appear
```

## 5. Application-level settings (after the databases exist)

- **Disable the database manager:** `bash manage.sh` offers it as soon as it
  has created a database, and so does `bash setup.sh` once one exists
  (`ODOO_LIST_DB=False` in `.env`). Until then, `/web/database/manager` lists
  the databases to anyone and can create, drop and **download** them
  protected only by the master password. `setup.sh` generates that password
  at random on a new server and offers to replace a short one. Once
  disabled, nginx refuses every address under `/web/database/` itself (403).
- **Password reset tells whether a login exists** ("No account found for
  this login" against "instructions sent"), which is Odoo's own behaviour;
  nginx only slows it down (30 a minute for one address). Where every user
  signs in through single sign on, turn it off: *Settings → General Settings
  → Permissions → Password Reset*.
- **No login with a password everybody knows.** A database restored from a
  developer's machine, or made by hand with the `odoo` command, still has
  the login it started with: `admin`, password `admin`. Whoever tries it
  on the sign-in page is an administrator. Restore (`bash manage.sh`, `d`,
  then `r`) tries such passwords on the users of what it has just restored
  and warns of each login that opens. The Security check does the same for
  every database, at any time. Neither changes a password: do that in
  Odoo, *Settings → Users → the user → Action → Change Password*. (A
  database made from the menu, `d` then `n`, has a random password for
  `admin` from the start.) What is tried: the login itself and `admin` for
  every user who works in the application, and a few more of the first
  guesses for administrators. It is not a test of how strong the other
  passwords are.
- **Two-factor authentication** for every admin user: *Preferences →
  Account Security → Two-factor authentication*. Make it policy. To ask it
  of everybody instead of trusting each one: install the module *2FA by
  mail* (`auth_totp_mail_enforce`), then *Settings → General Settings →
  Permissions → Enforce two-factor authentication*. Whoever has no app then
  gets a code by email at sign-in, so outgoing mail has to work first.
- **Password policy:** install the module *Password Policy*
  (`auth_password_policy`), then *Settings → General Settings → Permissions
  → Minimum Password Length*: 12 or more.
- **Signup stays invitation-only:** *Settings → General Settings →
  Customer Account → "On invitation"*.

The Security check (`bash manage.sh`, `v`, then `c`) reads the first three
in every database, under "Sign-in to the databases": logins that open with
a known password (✗, each named), the minimum length of a new password,
and the administrators who sign in with a password alone, by name. It
warns and changes nothing. Why they matter even with nginx in front: a
wrong password costs an attacker almost nothing. nginx lets one address
try 30 a minute, and Odoo's own pause after 10 wrong ones is counted by
each of its workers separately.

## 5b. Docker on the host

Docker itself is part of the attack surface, and `docker` group membership is
root on the machine.

- Put only administrators in the `docker` group.
- Keep other people's accounts off this server where you can. Every account,
  with or without sudo, can read the command line of every process
  (`ps aux`) and can connect to the containers on their Docker addresses.
  `setup.sh` keeps the database password out of Odoo's command line for that
  reason (section 7 has the check); a secret typed as an argument of any
  command is visible the same way while that command runs.
- Never mount `/var/run/docker.sock` into a container (nothing in this stack
  does).
- Enable `live-restore` and default `no-new-privileges` in
  `/etc/docker/daemon.json`, then `sudo systemctl restart docker`:

  ```json
  { "live-restore": true, "no-new-privileges": true }
  ```
- Keep the host kernel and Docker patched (section 3). Containers share the
  host kernel, so a kernel escape is the one thing no container setting
  prevents.

## 5c. What the containers are held to

Set in `docker-compose.yml`; nothing to do, listed so you know what a
scanner will and will not find.

- **No capabilities** beyond the few the database and nginx need to start,
  and no way to gain new ones (`no-new-privileges`), on every container.
  certbot, which holds every private key and talks to the internet, has
  none at all.
- **Read only images** for the database, nginx, certbot, the converter and
  its gate: nothing in them can be changed from inside. Their data and
  scratch space are volumes and memory. Odoo is not read only: it runs as an
  unprivileged user that cannot change the image either, and the documented
  quick patch (`pip install` as root for a module your own addons need) has
  to keep working.
- **Live updates have a bound per address.** Every open browser holds one
  connection to `/websocket`; one address may hold 200, and the Odoo
  container may hold 65536 open files, so neither one machine nor a few
  hundred users can use up what the live update process can hold.
- **A bound on processes** for every container, so one that multiplies
  without end cannot use up every process the server has.
- **When the server runs out of memory** the kernel stops an Odoo worker,
  which Odoo starts again, before the database or the SSH service.
- **Logs**: Odoo and nginx keep 20 files of 50 MB each, the closed ones
  compressed (weeks on most servers). Read them with
  `docker compose logs --since 24h nginx`. They are gone when the container
  is removed (`docker compose down`), so for an incident copy them out first:
  `docker compose logs --no-color nginx > nginx.log`. For longer keeping,
  send them to another machine.

## 5d. The database on another server

Only when setup was answered "On another server" (`SERVER_DATABASE=external`
in `.env`; README → Where the database is).

**Check first how the connection is protected**: `grep '^DB_SSLMODE=' .env`.
A production server should say `verify-full`:

- `verify-full` (the default, and what an empty or unknown value means):
  TLS with the certificate checked on every connection, against the
  authority file in `db-client/ca.crt`. An unencrypted connection, a
  certificate from another authority or for another name: no connection at
  all.
- `require`: TLS, certificate not checked. Nobody reads along, but a
  machine on the network that takes the database server's address (a
  compromised machine on the same network segment is enough) is not told
  apart, sees everything and can ask for the password. Close it with the
  server's certificate file, a self signed one will do: `bash setup.sh`,
  first protection.
- `disable`: no encryption. Acceptable only for two servers alone on a
  network. Refused when the database server's address is a public one.

The two weaker ones are named at every check and on the status screen, and
none of the three falls back to less by itself. What the ePHEM server
enforces whatever the choice, with no setting to turn it off:

- **A role that is not an administrator**: `LOGIN` and `CREATEDB` only. A
  superuser, `CREATEROLE`, `REPLICATION`, `BYPASSRLS`, or a member of the
  roles that read every table or the server's files is refused.
- **A check before Odoo starts**, repeated by the Security check of
  `bash manage.sh` and at any time with `bash scripts/external-db.sh check`.
  With the certificate checked it also reports the day that certificate
  expires: once expired, Odoo cannot connect at all. That day is watched
  without anybody running the check: from 30 days before, the first screen
  of `bash manage.sh` shows a warning and the nightly backup writes one into
  its log (`backups/backup.log`, lines with WARNING), and the status screen
  shows the days left. Renew it before then; a certificate from the same
  authority needs nothing on the ePHEM server.
  A change of address, role, password or protection in setup counts
  only once the check has passed with it; until then, and when the run is
  stopped, the server keeps what it worked with.
- **Its own databases only**: lists, backups, restores and deletes never
  reach a database another role owns on that server.

What the database server has to hold, which is its administrator's part
(`bash scripts/external-db.sh request` prints it as one page with this
server's address filled in):

- PostgreSQL listening on a **private address** only, port 5432 open in the
  firewall to the **ePHEM server's address only**. Never on the internet:
  the check warns when the address is a public one.
- `ssl = on`, TLS 1.2 or later, a certificate that names what ePHEM
  connects to. Its private key never leaves that server; ePHEM needs only
  the public authority file: the root certificate of your organisation's
  authority or of your cloud provider where there is one (a renewed
  certificate then changes nothing on the ePHEM server), else a self signed
  certificate, which protects the connection just as well (README has the
  one command). ePHEM cannot present a client certificate.
- Optional, for the curve of that connection's key exchange (section 5f):
  `ssl_ecdh_curve = 'secp384r1'` in `postgresql.conf` (from PostgreSQL 18
  on the setting is named `ssl_groups`) gives P-384 in place of a 256-bit
  curve. ePHEM connects either way.
- One line in `pg_hba.conf` for the role, and no wider one:
  `hostssl  all  ROLE  EPHEM_SERVER_ADDRESS/32  scram-sha-256`.
  `hostssl` refuses a connection without TLS on the server's side as well.
  `all` databases is needed: ePHEM creates its databases itself and listens
  on the one named `postgres` for its live updates. A line limited to one
  database is the usual reason the chat stops working on a split setup.
- The role's password: 12 characters or more, from letters, digits and
  `_ . ~ + = @ % ^ , : / -`. ePHEM keeps it in three files, and only these
  signs come through all of them unchanged; setup refuses any other.
- The superuser of that server logs in locally only.
- No connection pooler in transaction mode in between (it breaks the live
  updates), and no timeout that closes idle sessions.
- Its own backups of the whole server, off that machine. ePHEM's nightly
  backup still runs from the ePHEM server (dumps of its databases plus the
  uploaded files, which never leave the ePHEM server).

Keep both machines in the same site and on the same private network: a page
makes hundreds of queries, and the check reports the time each one takes.

What that server's log shows of ePHEM: its role's connections from the
ePHEM server's address, to ePHEM's databases and to the one named
`postgres` (the live updates, and every look at whether the server
answers). Day to day (the menus, the check, the nightly backup, module
updates) that leaves no `FATAL` line there, so one from that address is
worth a question.

## 5e. An HTTPS certificate of your own

Where the nginx on the server serves a certificate your organisation
brought (`bash scripts/own-cert.sh`, README → A certificate of your own)
instead of a Let's Encrypt one:

- **The key.** ePHEM keeps its own copy in the certificate volume
  (`certbot-etc`, under `own/`), readable by root only, next to the Let's
  Encrypt keys and held the same way: nginx reads the volume read only, and
  it is not part of the nightly backup. The key file you gave is not needed
  on the server afterwards. Keep one copy where your organisation keeps its
  keys (a rebuilt server needs the files again), and delete the one on the
  server (`shred -u FILE`): a key lying in a home directory is what leaks.
- **A new key at each renewal** is the better habit (a new request to the
  authority), and costs nothing here: the script takes whatever key belongs
  to the new certificate.
- **The end of its validity** is yours to watch. ePHEM warns from 30 days
  before, on the first screen of `bash manage.sh` and in the nightly backup
  log (`backups/backup.log`), but only to somebody who looks at one of the
  two. Put the date in the calendar of whoever asks the authority.
- **What is refused**: a key under 2048 bits (RSA), a certificate signed
  with SHA-1 or MD5, a certificate past its end or not valid yet, one that
  does not name the domain. A self signed certificate is accepted, with a
  remark: browsers warn about it on every computer that was not told to
  trust it.
- **Protocols and ciphers** are the same as with Let's Encrypt (TLS 1.2 and
  1.3, set once for every domain); the certificate does not change them,
  nor the key exchange (section 5f).

## 5f. Post-quantum encryption, and the 256-bit curves: what is covered

The risk that counts today is "record now, decrypt later": somebody keeps a
copy of encrypted traffic, or of an encrypted file, and opens it once a
quantum computer exists. So what has to be closed first is the key exchange
of connections that cross the internet, and files that are kept for years.
A certificate is another matter: its signature cannot be broken after the
fact, only while it is in use.

**December 2026: the 256-bit curves.** A joint statement of ONCD, NSA and
CISA (2 December 2026) says that AI models have made discoveries that
affect some of the cryptography in use today, with no immediate and
widespread threat. NSA's advice that came with it ("Immediate Actions to
Push Toward Post-Quantum") asks to find and leave, among other things,
elliptic curves other than P-384 and P-521, and EdDSA. That names the
256-bit curves nearly everything uses: P-256, X25519 and Ed25519. RSA is not
on that list (3072 bits or more for a new key), and nothing said so far
touches the post-quantum algorithms. No attack has been published: this is
a precaution, and ePHEM takes it wherever it locks nobody out.

| Part | Where it stands |
|---|---|
| Browser to the nginx on the server | Post-quantum key exchange (`X25519MLKEM768`) when the server's nginx knows it, which takes OpenSSL 3.5 or later. It is a hybrid, and holds as long as one of its two halves does. A client that does not offer it is given P-384 when it knows that curve, which nearly all do, and a 256-bit curve (X25519, P-256) only when it knows nothing else |
| Browser to a proxy on another machine | That machine's OpenSSL decides. From 3.5 on (Ubuntu 26.04) nginx and Apache offer the post-quantum key exchange by themselves with the config ePHEM writes; an older one (Ubuntu 24.04) does not. P-384 for the other clients takes two lines there (below) |
| Let's Encrypt certificates | Classic: no public authority issues post-quantum certificates yet. The key is P-384 for every new certificate. One whose key is on P-256 gets a P-384 key at its next renewal, or now with `bash scripts/rekey-certs.sh` |
| A certificate of your own | Whoever issues it decides. Ask for a P-384 or an RSA 3072 key; the Security check names one whose key is on a 256-bit curve |
| Backups (`BACKUP_AGE_RECIPIENT`) | Post-quantum with a key of that kind, a hybrid too, which needs age 1.3 or later on the server: README → Backups, "A post-quantum key". A classic key is not, and rests on X25519 alone: the Security check warns of it |
| ePHEM to a database on another server | Classic: the app image carries OpenSSL 3.0, which has no post-quantum key exchange. Keep that connection on a private network (section 5d). The curve is the database server's choice: P-256 or X25519 as PostgreSQL comes, P-384 with one line there (section 5d) |
| SSH to the server | Ubuntu 24.04 and 26.04 prefer a post-quantum key exchange by default (OpenSSH 9.0 and later). The keys people log in with are theirs: an Ed25519 key is on a 256-bit curve, an RSA key of 3072 bits or more is not |
| Deploy keys for the ePHEM modules | New ones are RSA 4096. An Ed25519 one made before keeps working; a new one (`bash scripts/request-addons-access.sh`) has to be put in its place on GitHub by the ePHEM team |

Nothing to switch on for the first row on a new server: `bash setup.sh`
writes the nginx config with it. A server set up before keeps what it had
until it is applied: its setup version is then behind the one of these
scripts, the first screen of `bash manage.sh` says so after a `git pull`,
and Update (`u`), then `s`, or `bash scripts/server-update.sh`, brings
nginx, its config, the renewal and the certificates up to date in one go,
with no restart of Odoo (update 1, `scripts/updates/001-encryption.sh`).
The Security check (`v`, then `c`) has a line "HTTPS key exchange" that
says where this server stands. An nginx that does not know a name in the list
would refuse the whole config, which is why ePHEM asks the nginx first and
writes only a list it takes:

| The server's nginx | The line ePHEM writes | A client without the post-quantum key exchange gets |
|---|---|---|
| OpenSSL 3.5 or later | `ssl_ecdh_curve X25519MLKEM768/secp384r1/X25519:prime256v1;` | P-384, on TLS 1.3 and 1.2 |
| An older OpenSSL | `ssl_ecdh_curve secp384r1:X25519:prime256v1;` | P-384 on TLS 1.2; on TLS 1.3 the curve it asks for first, mostly X25519 |

The slashes are what make the difference. In a plain list the client's
first choice wins whatever the order says; with the list in groups nginx
asks the client again for a curve of an earlier group when it knows one.
`ssl_prefer_server_ciphers on` does the same for TLS 1.2. The six ciphers
are the ones of before, the 256-bit ones first.

**The certificates.** `bash scripts/rekey-certs.sh --list` shows the key of
each one, and without an argument the script gives every Let's Encrypt
certificate on P-256 a new one with a P-384 key (the same name, no
downtime, and well within Let's Encrypt's limit of five a week for a name).
An RSA certificate is left as it is unless you add `--all`.

**A proxy on another machine.** ePHEM cannot ask that machine which OpenSSL
it has, so the file it writes for it leaves the key exchange to it. With
OpenSSL 3.5 or later there (`openssl version`), these two lines in the
server block of port 443 give the order of the first row. Test before the
reload (`nginx -t`, `apachectl configtest`): an older OpenSSL refuses them.

```nginx
ssl_prefer_server_ciphers on;      # in place of "off"
ssl_ecdh_curve X25519MLKEM768/secp384r1/X25519:prime256v1;
```

```apache
SSLHonorCipherOrder on
SSLOpenSSLConfCmd Groups X25519MLKEM768/secp384r1/X25519:prime256v1
```

Add them again after you copy a newer file from ePHEM over the old one.
The certificate on that machine is its own certbot's: a P-384 key with
`certbot renew --cert-name YOUR.DOMAIN --force-renewal --key-type ecdsa --elliptic-curve secp384r1`.

## 6. Backups that survive the server

`scripts/backup.sh` runs nightly via cron (README → Backups). Three
settings in `.env` decide whether those backups help you on a bad day:

- `BACKUP_AGE_RECIPIENT` — encrypts every snapshot; the private key stays
  off the server. Without it, dumps of health data sit on disk in plain
  text.
- `BACKUP_PING_URL` — a free healthchecks.io / Uptime Kuma check that
  alerts you when backups **stop** arriving.
- Copy snapshots **off the server** (rclone to object storage, a second
  machine, a regional hub). A backup on the same disk dies with the disk.

Rehearse a restore at least once — a backup that has never been restored
is not yet known to work.

## 7. Verify

```bash
# Public listeners: expect sshd (22) and docker-proxy (80, 443) ONLY.
# 8069/8072/5432 must NOT appear on 0.0.0.0 — loopback or absent is correct.
# Proxy mode: 8069 and 8072 on PROXY_BIND_HOST only, no 80/443.
sudo ss -tlnp
# Proxy mode: only the proxy machine may reach them (expect a ✓ line and two
# rules naming PROXY_BIND_HOST)
bash scripts/proxy-firewall.sh status

# The database password is not in the process list (expect 0; otherwise
# run bash setup.sh again, it rewrites odoo.conf)
ps aux | grep '[o]doo' | grep -c -- --db_password

# No login that opens with a password everybody knows, a minimum length for
# new passwords, a second factor for the administrators: the part "Sign-in
# to the databases" of
bash manage.sh        # v (Status and checks), then c (Security check)

# The app's database role must not be a superuser (expect superuser=f)
docker compose exec db psql -U odoo -d postgres -c \
  "SELECT rolname, rolsuper FROM pg_roles WHERE rolname = 'odoo';"
# Database on another server instead (section 5d): the connection, the
# certificate, the role and the chat path in one go (expect "fit for ePHEM")
bash scripts/external-db.sh check

# A certificate of your own (section 5e): what is kept, until when, and
# which domains use it; then what nginx really answers with (the dates)
bash scripts/own-cert.sh list
echo | openssl s_client -connect 127.0.0.1:443 -servername YOUR.DOMAIN 2>/dev/null | openssl x509 -noout -issuer -dates

# Post-quantum key exchange (section 5f), asked from a machine whose OpenSSL
# is 3.5 or later (openssl version). Expect a line
# "Negotiated TLS1.3 group: X25519MLKEM768". An older OpenSSL cannot ask for
# it and shows "Server Temp Key: X25519" whatever the server offers.
echo | openssl s_client -connect YOUR.DOMAIN:443 -servername YOUR.DOMAIN 2>/dev/null | grep -i 'negotiated\|temp key'
# P-384 before the 256-bit curves (section 5f), asked as a client that knows
# no post-quantum key exchange and wants X25519 first. Expect secp384r1 in
# the answer, from any OpenSSL (TLS 1.2 as well: add -tls1_2 and take
# -groups away). X25519 there: the Security check says why.
echo | openssl s_client -connect YOUR.DOMAIN:443 -servername YOUR.DOMAIN -groups X25519:secp384r1 2>/dev/null | grep -i 'negotiated\|temp key'
# The key of each certificate (expect P-384, or RSA; P-256 is what
# bash scripts/rekey-certs.sh changes)
bash scripts/rekey-certs.sh --list
# All of section 5f that a script can apply, looked at in one go (expect
# "Nothing to apply"; it changes nothing with --check)
bash scripts/encryption-update.sh --check

# The setup version of this server and of these scripts (expect the same
# number twice; it changes nothing with --check)
bash scripts/server-update.sh --check

# Nobody gets a certificate for a name that is not yours (expect a failed
# handshake, no certificate printed), nor by IP address
openssl s_client -connect YOUR.DOMAIN:443 -servername not-ours.example </dev/null 2>&1 | grep -c 'BEGIN CERTIFICATE'   # 0
openssl s_client -connect YOUR.DOMAIN:443 -noservername </dev/null 2>&1 | grep -c 'BEGIN CERTIFICATE'                  # 0

# The session cookie is Secure and HttpOnly (expect both words)
curl -s -D - -o /dev/null https://YOUR.DOMAIN/web/login | grep -i '^set-cookie: session_id'

# Everything this stack can verify about itself, in one place
bash manage.sh        # v (Status and checks), then c (Security check)

# RPC endpoints blocked (expect 403, unless you opened them for this domain
# or your address in manage.sh, Web access (w), then p), also under a language
# code, which is how they were reached until November 2026
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://YOUR.DOMAIN/xmlrpc/2/common
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://YOUR.DOMAIN/en/xmlrpc/2/common
# Database manager: 403 once disabled, throttled (429 after ten) while enabled
curl -s -o /dev/null -w '%{http_code}\n' https://YOUR.DOMAIN/web/database/manager
curl -s -o /dev/null -w '%{http_code}\n' https://YOUR.DOMAIN/en/web/database/manager

# Login throttle: repeated POSTs must start returning 429
for i in {1..40}; do curl -s -o /dev/null -w '%{http_code} ' -X POST https://YOUR.DOMAIN/web/login; done; echo

# A recent backup exists and (if configured) is encrypted
ls -lh backups/ | tail
```

## 8. What a scanner will still report, and why

A penetration test of a server set up this way comes back with a short
list. These are the lines to expect, checked in November 2026 with ZAP,
nuclei and testssl against a test server; none of them is a way in.

- **Content-Security-Policy has only `frame-ancestors`** (reported as
  unsafe-inline, wildcard directive, missing fallback). Odoo's web client is
  built on inline scripts and compiled templates, so a strict policy breaks
  it. nginx adds the one directive that is safe everywhere, and Odoo keeps
  `default-src 'none'` on the files it serves.
- **Cross-Origin-Opener, Embedder and Resource-Policy headers are absent.**
  The resource policy would stop the images of ePHEM emails from loading in
  webmail; the other two bring nothing without it.
- **The cookie `frontend_lang` is not HttpOnly.** Odoo's own scripts read
  it. It holds a language code. The session cookie is HttpOnly.
- **Odoo's version is readable** at `/web/webclient/version_info`. Odoo's
  mobile app and some public pages ask for it; hiding it breaks them and
  hides little, since every page shows that this is Odoo 18. What it does
  tell is the date of the build: keep the app image current.
- **gzip with HTTPS (BREACH).** Compression stays on: the attack needs a
  secret and attacker chosen text in the same answer, thousands of times,
  and many ePHEM users are on slow links.
- **Error answers of the JSON endpoints carry a Python traceback.** Odoo
  writes it into every error it returns, with or without debug mode.
- **Password reset tells whether a login exists.** See section 5.
- **The certificate chain and OCSP lines** depend on the certificate
  authority, not on this server.

What must NOT be on the list: an answer from `/xmlrpc`, `/jsonrpc` or
`/web/database/` (with or without `/en/` in front), a certificate handed to
a request by IP address, TLS below 1.2, a cookie without Secure, or any open
port besides 80 and 443 (and 22).
