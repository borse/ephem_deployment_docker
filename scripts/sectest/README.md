# Security test of a production setup

Four things live here.

## 1. `probe.py`: ask a real server from outside

```bash
python3 scripts/sectest/probe.py ephem.health.gov.xx            # from a laptop, not the server
python3 scripts/sectest/probe.py ephem.health.gov.xx --burst    # also the throttles (noisy)
```

It only asks: nothing is changed and no password is tried. Each line is
something the server must refuse (the RPC endpoints and the database manager,
with and without a language code in front, a certificate for a request by IP
address, TLS below 1.2, a cookie without Secure). Python 3.8, no package.

## 2. The rig: a throwaway production server to attack

What the November 2026 test ran on. A container with systemd and its own
Docker stands in for an Ubuntu server, so `bash setup.sh` runs as it does in
production (Server deploy, nginx, HTTPS in the same run), and other containers
on the same network are the machines of an attacker, of the proxy, and of a
certificate authority. Nothing of the developer stack is touched.

```bash
R=scripts/sectest
docker build -t pentest-server:local -f $R/server.Dockerfile $R
docker build -t pentest-attacker:local -f $R/client.Dockerfile $R
docker network create --subnet 10.77.0.0/24 pentest-net
docker volume create pentest-dind; docker volume create pentest-containerd

# The server. Both volumes are needed: Docker 29 keeps images in
# /var/lib/containerd, and on the container's own filesystem the app image
# does not unpack ("failed to convert whiteout file").
docker run -d --name pentest-srv --hostname ephem-prod --privileged --cgroupns=private \
  --tmpfs /run --tmpfs /run/lock --tmpfs /tmp:exec \
  -v pentest-dind:/var/lib/docker -v pentest-containerd:/var/lib/containerd \
  --network pentest-net --ip 10.77.0.10 pentest-server:local

# Two other machines: one attacks, one plays the proxy of proxy mode.
docker run -d --name pentest-attacker --network pentest-net --ip 10.77.0.66 \
  --cap-add NET_ADMIN --cap-add NET_RAW pentest-attacker:local
docker run -d --name pentest-proxy --network pentest-net --ip 10.77.0.20 \
  --cap-add NET_ADMIN pentest-attacker:local

# A certificate authority that speaks ACME (Let's Encrypt's own test server)
# and a DNS that points every name at the server.
docker run -d --name pentest-challtestsrv --network pentest-net --ip 10.77.0.31 \
  ghcr.io/letsencrypt/pebble-challtestsrv:latest -defaultIPv6 "" -defaultIPv4 10.77.0.10 \
  -http01 "" -https01 "" -tlsalpn01 "" -doh ""
docker run -d --name pentest-pebble --network pentest-net --ip 10.77.0.30 \
  -e PEBBLE_VA_NOSLEEP=1 -e PEBBLE_WFE_NONCEREJECT=0 \
  -v "$PWD/$R/pebble-config.json:/test/config/pebble-config.json:ro" \
  ghcr.io/letsencrypt/pebble:latest -config /test/config/pebble-config.json -dnsserver 10.77.0.31:8053
```

Inside the server (`docker exec -it pentest-srv bash`), once:

1. On WSL the kernel says "microsoft" and the scripts would take the server
   for a Windows machine: `echo "Linux version 6.8.0-45-generic" > /srv/v &&
   mount --bind /srv/v /proc/version` (again after each restart of the
   container).
2. An account as on a real server: `useradd -m -G docker,sudo deploy` with
   passwordless sudo, and this checkout copied to `/home/deploy/ephem-deploy`
   (`git ls-files | tar` from the developer machine; `docker cp` cannot write
   into `/tmp` there, it is in memory).
3. The addons without a GitHub key: a bare clone of the ePHEM branch at
   `/srv/ePHEM.git`, `git config --global url.file:///srv/ePHEM.git.insteadOf
   git@github-ephem-addons:borse/ePHEM.git`, and a stand-in
   `/usr/local/bin/ssh` that answers `ssh -T git@github...` with "successfully
   authenticated" and hands everything else to `/usr/bin/ssh`.
4. certbot pointed at the test authority, before the first certificate:
   `printf 'server = https://10.77.0.30:14000/dir\nno-verify-ssl = true\n'`
   into `/etc/letsencrypt/cli.ini` of the `certbot-etc` volume. No `dig` on
   the server (setup then skips its DNS check), or a stand-in that prints
   10.77.0.10.

Then `bash setup.sh` as `deploy`, with a domain such as
`ephem.health.example`, and attack from `pentest-attacker` (it has nmap,
testssl.sh in `/opt/testssl`, Python with requests and websocket-client;
add `10.77.0.10 ephem.health.example` to its `/etc/hosts`). `ws_flood.py`
is the live update flood: `python3 ws_flood.py 260 30` asks for 260
connections and holds them 30 seconds.

What this rig can show that the developer machine cannot: each client has
its own address (rate limits per address, the proxy firewall with real
packets, a restart of the server with `docker restart pentest-srv`), and
certificates are issued, renewed and deleted for real.

Remove everything afterwards (about 10 GB):

```bash
docker rm -f pentest-srv pentest-attacker pentest-proxy pentest-pebble pentest-challtestsrv
docker volume rm pentest-dind pentest-containerd; docker network rm pentest-net
```

## 3. The database on another server

Two levels, both on throwaway containers only.

**The quick one**, about a minute, on the developer machine:

```bash
bash scripts/test-external-db.sh
EPHEM_TEST_IMAGE=borrs/ephem:1.0.6 bash scripts/test-external-db.sh   # a given app image
```

It renders the override file for the six combinations of the way in and the
place of the database, then runs the check (`scripts/external-db-check.py`)
against a real PostgreSQL with TLS and expects a refusal for each thing that
must be refused: a certificate from another authority or for another name, no
TLS, a wrong password, an administrator role, a role without `CREATEDB`, a
`pg_hba.conf` limited to one database, a PgBouncer in transaction mode. It also
covers the two weaker protections (`DB_SSLMODE=require` and `disable`): accepted
with their warning, refused when the container or `odoo.conf` says otherwise,
never a silent fall back to clear text, never clear text to a public address. Run it
after any change to `scripts/stack-lib.sh`, `scripts/external-db.sh` or the
check.

**The full one**: the rig of section 2 plus one more machine that is the
database server, so `bash setup.sh` itself is run with "On another server"
and the chat is tested through the real stack.

```bash
# A certificate authority and a server certificate for the name db.ephem.test
mkdir -p rig/ca rig/pg && cd rig
openssl req -x509 -newkey rsa:2048 -nodes -days 400 -subj "/CN=rig test authority" \
  -keyout ca/ca.key -out ca/ca.crt
openssl req -newkey rsa:2048 -nodes -subj "/CN=db.ephem.test" -keyout pg/server.key -out pg/server.csr
printf 'subjectAltName=DNS:db.ephem.test\n' > pg/ext
openssl x509 -req -in pg/server.csr -CA ca/ca.crt -CAkey ca/ca.key -CAcreateserial \
  -days 400 -extfile pg/ext -out pg/server.crt
printf 'local all all trust\nhostssl all ephem_app 10.77.0.10/32 scram-sha-256\n' > pg/pg_hba.conf

# The database machine: PostgreSQL with TLS on its own address, nothing else
docker run -d --name pentest-dbsrv --network pentest-net --ip 10.77.0.40 \
  -e POSTGRES_PASSWORD=superuser_of_the_rig -v "$PWD/pg:/certs:ro" postgres:16-alpine \
  sh -c 'cp /certs/server.crt /certs/server.key /var/lib/postgresql/ &&
         chown postgres /var/lib/postgresql/server.* && chmod 600 /var/lib/postgresql/server.key &&
         exec docker-entrypoint.sh postgres -c ssl=on \
           -c ssl_cert_file=/var/lib/postgresql/server.crt -c ssl_key_file=/var/lib/postgresql/server.key \
           -c hba_file=/certs/pg_hba.conf -c listen_addresses=10.77.0.40'
docker exec pentest-dbsrv psql -U postgres -c \
  "CREATE ROLE ephem_app LOGIN CREATEDB PASSWORD 'rig_password_0123456789'"
# A database of another system on the same server: ePHEM must never list or touch it
docker exec pentest-dbsrv psql -U postgres -c "CREATE DATABASE payroll_of_someone_else"
```

Copy `ca/ca.crt` into the server, run `bash setup.sh` as `deploy` and answer
the database question with **2**: name `db.ephem.test`, address 10.77.0.40,
role `ephem_app`, the password above, the path of the copied file.

`chat_probe.py` then tells whether live updates work, from another machine
of the network, through whatever is in front of Odoo:

```bash
python3 chat_probe.py http://10.77.0.10 DATABASE admin PASSWORD                          # nginx, or direct with :8069
python3 chat_probe.py http://10.77.0.10:8069 DATABASE admin PASSWORD http://10.77.0.10:8072   # proxy mode
```

It logs in, creates a channel, opens `/websocket`, posts a message over HTTP
and waits for it on the websocket: the same path a chat message takes, through
the `LISTEN` Odoo holds on the database server. Python 3, no package.

What to try, each of which was run in December 2026:

- the three ways in with the database on the other machine: setup passes, no
  `ephem-db` container, the probe gets its message (35 to 80 ms there)
- the line of `pg_hba.conf` limited to one database
  (`hostssl DATABASE ephem_app ...`, then `SELECT pg_reload_conf()`): the probe
  fails, `bash scripts/external-db.sh check` refuses and prints the line that is
  needed; with the line put back Odoo recovers by itself within a minute
- a wrong password on the run that moves a server with local databases: the
  check refuses, `.env` says `local` again, no override file, Odoo still runs
  on its own container, backups still work
- on a server that already runs on the other machine: a change of protection
  with a wrong authority file, a change to "Not encrypted" while `pg_hba.conf`
  has only the `hostssl` line, a wrong password, and a setup run killed after
  "docker-compose.override.yml written" (`pkill -TERM -f '^bash setup.sh$'`):
  each time `.env`, `odoo.conf` and the override file are as before, and Odoo
  never restarted
- the move itself: snapshot, setup with the typed word, restore; the local
  volume `postgres-data` is still there, the other system's database is
  neither listed nor dumped
- `docker restart pentest-srv` (mount `/proc/version` again): the stack and
  the chat come back by themselves

## 4. Sign-in to the databases

About three minutes, on the developer machine, in throwaway containers:

```bash
bash scripts/test-signin.sh
EPHEM_TEST_IMAGE=borrs/ephem:1.0.6 bash scripts/test-signin.sh   # a given app image
```

It makes a real Odoo database the way one is made by hand (`admin` keeps
the password `admin`), adds users with and without a weak password, and
expects the restore and the Security check to find exactly the weak ones,
Odoo itself to agree, both screens to ask nothing and to leave every
stored password as it is, and the lines about the minimum password length
and the second factor to follow the settings.

On the rig, what to try by hand: make a database with the `odoo` command,
sign in from the attacker with `admin` and `admin` (it works), take a
snapshot, delete the database and restore it from the menu: the restore
names `admin` and says where to change its password. Change it in Odoo,
run the Security check: the ✗ is gone, and `admin` with `admin` is refused
from the attacker.
