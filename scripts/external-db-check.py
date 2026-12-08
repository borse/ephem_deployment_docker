#!/usr/bin/env python3
"""ePHEM: is the database on the other server safe and fit to run on?

Run by scripts/external-db.sh inside a throwaway container of the Odoo
service, so it sees exactly what Odoo will see: the same network, the same
address, password and certificate authority (the container's environment),
the same odoo.conf. It changes nothing on the database server. With --full
(what setup.sh runs before it starts Odoo) it also creates a small database,
adds the two extensions ePHEM needs to it, and drops it again.

Every line is one finding. A cross is a refusal: Odoo must not be started on
that server until it is gone. Exit 0 = fit, 10 = refused.

--sslmode says how the connection is meant to be protected (DB_SSLMODE in
.env): verify-full (encrypted, certificate checked: the default and the
recommended one), require (encrypted, certificate not checked) or disable
(not encrypted). The check holds the container and odoo.conf to it, and says
in plain words what the two weaker ones leave open.

Python standard library and psycopg2 only (both in the app image).
"""
import datetime
import ipaddress
import os
import re
import secrets
import select
import socket
import ssl
import struct
import subprocess
import sys
import time

GREEN, YELLOW, RED, CYAN, NC = "\033[0;32m", "\033[1;33m", "\033[0;31m", "\033[0;36m", "\033[0m"
FULL = "--full" in sys.argv[1:]
# setup.sh, on the run that moves a server to this database: Odoo still runs
# on its own container, and odoo.conf gets its db_sslmode line only once this
# check has passed. Never passed by anything else.
SWITCHING = "--switching" in sys.argv[1:]
MODE = "verify-full"
if "--sslmode" in sys.argv[1:-1]:
    MODE = sys.argv[sys.argv.index("--sslmode") + 1]
if MODE not in ("verify-full", "require", "disable"):
    MODE = "verify-full"
# The line pg_hba.conf needs there: hostssl refuses a connection without TLS
# on the server's side as well.
HBA_KIND = "host   " if MODE == "disable" else "hostssl"

HOST = os.environ.get("HOST", "")
PORT = os.environ.get("PORT", "5432")
ROLE = os.environ.get("USER", "odoo")
PASSWORD = os.environ.get("PGPASSWORD") or os.environ.get("PASSWORD", "")
CA = os.environ.get("PGSSLROOTCERT", "")
ODOO_RC = os.environ.get("ODOO_RC", "/etc/odoo/odoo.conf")

# Oldest server ePHEM is run on. The newest is whatever the pg_dump in this
# image can read: a newer server could not be backed up from here.
MIN_SERVER = 13

refused = 0
warned = 0


def ok(text):
    print("  %s✓%s %s" % (GREEN, NC, text))


def note(text):
    print("  %s→%s %s" % (CYAN, NC, text))


def warn(text, *more):
    global warned
    warned += 1
    print("  %s!%s %s" % (YELLOW, NC, text))
    for line in more:
        print("     " + line)


def refuse(text, *more):
    global refused
    refused += 1
    print("  %s✗%s %s" % (RED, NC, text))
    for line in more:
        print("     " + line)


def finish():
    print("")
    if refused:
        print("  %s✗ Refused: %d point(s) above.%s Odoo must not run on this database server until they are fixed."
              % (RED, refused, NC))
        sys.exit(10)
    if warned:
        print("  %s✓ The database server is fit for ePHEM%s (%d point(s) to look at above)." % (GREEN, NC, warned))
    else:
        print("  %s✓ The database server is fit for ePHEM.%s" % (GREEN, NC))
    sys.exit(0)


def conf_value(key):
    """One key of odoo.conf, None when the line is not there."""
    try:
        with open(ODOO_RC, encoding="utf-8") as handle:
            for line in handle:
                found = re.match(r"\s*%s\s*=\s*(.*?)\s*$" % re.escape(key), line)
                if found:
                    return found.group(1)
    except OSError:
        return None
    return None


# ── 1. What this server was told ──────────────────────────────────────────
print("  Database server: %s, port %s, role %s" % (HOST or "(not set)", PORT, ROLE))
print("")
if not HOST or not PORT.isdigit():
    refuse("DB_HOST or DB_PORT is missing in .env: run bash setup.sh")
    finish()
if not PASSWORD:
    refuse("DB_PASSWORD is empty in .env: run bash setup.sh")
    finish()
have_mode = os.environ.get("PGSSLMODE", "")
if have_mode != MODE:
    if MODE == "verify-full":
        refuse("this container would not check the database server's certificate (PGSSLMODE is '%s')" % have_mode,
               "docker-compose.override.yml is not the one setup.sh writes: run bash setup.sh")
    else:
        refuse("this container connects with PGSSLMODE '%s', .env says DB_SSLMODE=%s" % (have_mode, MODE),
               "docker-compose.override.yml is not the one setup.sh writes: run bash setup.sh")
if MODE == "verify-full":
    try:
        with open(CA, encoding="ascii", errors="replace") as handle:
            ca_text = handle.read()
        if "BEGIN CERTIFICATE" not in ca_text:
            raise ValueError("no certificate in it")
        trust = ssl.create_default_context(cafile=CA)
    except (OSError, ValueError, ssl.SSLError) as error:
        refuse("the certificate authority file db-client/ca.crt cannot be used: %s" % error,
               "It is the file that signed the database server's certificate (PEM text, public).",
               "Its administrator gives it; run bash setup.sh to put it in place.")
        finish()
else:
    # Encrypted without a check: any certificate is taken.
    trust = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    trust.check_hostname = False
    trust.verify_mode = ssl.CERT_NONE

sslmode = conf_value("db_sslmode")
if sslmode != MODE and not SWITCHING:
    have_line = "no db_sslmode line" if sslmode is None else "db_sslmode = " + sslmode
    if MODE == "verify-full":
        refuse("odoo.conf has %s: Odoo itself would not check the database server's certificate" % have_line,
               "Run bash setup.sh: it writes db_sslmode = verify-full.")
    else:
        refuse("odoo.conf has %s, .env says DB_SSLMODE=%s: Odoo itself would connect another way than"
               " the backups do" % (have_line, MODE),
               "Run bash setup.sh: it writes db_sslmode = %s." % MODE)
for key, want in (("db_host", HOST), ("db_port", PORT)):
    have = conf_value(key)
    if have not in (None, "", "False", want):
        refuse("odoo.conf says %s = %s, .env says %s: Odoo would connect somewhere else" % (key, have, want),
               "Take the %s line out of odoo.conf (the address comes from .env)." % key)

# ── 2. The way there ──────────────────────────────────────────────────────
try:
    answers = socket.getaddrinfo(HOST, int(PORT), type=socket.SOCK_STREAM)
except socket.gaierror:
    refuse("the name %s is not known inside the Odoo container" % HOST,
           "A name that only /etc/hosts of this server knows does not reach a container.",
           "Run bash setup.sh and give the address of the database server (DB_HOST_IP).")
    finish()
address = answers[0][4][0]
try:
    public = ipaddress.ip_address(address).is_global
except ValueError:
    public = False
if public and MODE == "disable":
    # Stops here, before anything is sent: not even a login attempt in clear.
    refuse("%s is a public address, and the connection is set to not encrypted" % address,
           "Everything, the login included, would cross the internet readable.",
           "Run bash setup.sh and choose an encrypted connection (the first choice checks the",
           "server's certificate as well), or keep both servers on one private network.")
    finish()
if public and MODE == "require":
    warn("%s is a public address, and the server's certificate is not checked" % address,
         "Over the internet nothing tells the database server from a machine that poses as it.",
         "Run bash setup.sh and choose the first protection (certificate checked), and open",
         "the port to this server only.")
elif public:
    warn("%s is a public address: the database port is exposed to the internet" % address,
         "Keep the two servers on one private network and open the port to this server only.")

try:
    sock = socket.create_connection((address, int(PORT)), timeout=8)
except socket.timeout:
    refuse("no answer from %s port %s within 8 seconds" % (address, PORT),
           "A firewall drops the connection, or PostgreSQL listens on another address",
           "(listen_addresses in postgresql.conf), or the address is wrong.")
    finish()
except OSError as error:
    refuse("cannot connect to %s port %s: %s" % (address, PORT, error.strerror or error),
           "PostgreSQL is stopped there, listens on another address (listen_addresses),",
           "or a firewall rejects this server.")
    finish()

# ── 3. Encryption, and that it is the right server ────────────────────────
# PostgreSQL starts in clear and switches to TLS on request: ask, then check
# the certificate chain against the authority file. The name in the
# certificate is checked by libpq further down, with its own rules, the ones
# Odoo's connections will follow.
tls = None
try:
    sock.settimeout(8)
    sock.sendall(struct.pack("!ii", 8, 80877103))
    answer = sock.recv(1)
    if MODE == "disable":
        sock.close()
        warn("NOT encrypted: everything ePHEM reads and writes there crosses the network readable, and",
             "changeable, by any machine on the way. A machine that poses as the database server",
             "would not be noticed. Fit only for two servers on a network nobody else is on.",
             "That server offers encryption: run bash setup.sh and choose an encrypted connection."
             if answer == b"S" else
             "To encrypt: ssl = on on that server (it needs a certificate, a self signed one will do),"
             " then bash setup.sh.")
    elif answer != b"S":
        refuse("the database server does not offer TLS: nothing would be encrypted",
               "On that server: ssl = on in postgresql.conf, with a certificate (ssl_cert_file, ssl_key_file).",
               *(("Without it only the choice \"Not encrypted\" of bash setup.sh connects, and that one is for",
                  "two servers on a network nobody else is on.") if MODE == "require" else ()))
        finish()
    else:
        trust.check_hostname = False
        trust.minimum_version = ssl.TLSVersion.TLSv1_2
        tls = trust.wrap_socket(sock)
except ssl.SSLCertVerificationError as error:
    reason = error.verify_message or str(error)
    if "expired" in reason:
        refuse("the database server's certificate has expired", "Its administrator has to renew it.")
    else:
        refuse("the database server's certificate is not signed by db-client/ca.crt (%s)" % reason,
               "Either the authority file is not the right one, or this is not the database server.")
    finish()
except (ssl.SSLError, OSError) as error:
    refuse("the TLS handshake with the database server failed: %s" % error,
           "TLS 1.2 or later is required.")
    finish()

names = []
if MODE == "verify-full":
    cert = tls.getpeercert() or {}
    names = [value for kind, value in cert.get("subjectAltName", ())]
    for part in cert.get("subject", ()):
        for kind, value in part:
            if kind == "commonName" and value not in names:
                names.append(value)
    ok("encrypted with %s, certificate signed by db-client/ca.crt" % tls.version())
    try:
        expires = datetime.datetime.fromtimestamp(ssl.cert_time_to_seconds(cert["notAfter"]), datetime.timezone.utc)
        days = (expires - datetime.datetime.now(datetime.timezone.utc)).days
        if days < 30:
            warn("the database server's certificate expires in %d day(s), on %s"
                 % (days, expires.strftime("%Y-%m-%d")),
                 "Once it has expired Odoo cannot connect at all: ask its administrator to renew it now.")
        else:
            ok("its certificate is valid until %s (%d days)" % (expires.strftime("%Y-%m-%d"), days))
    except (KeyError, ValueError):
        pass
elif MODE == "require":
    warn("encrypted with %s, but the server's certificate is NOT checked" % tls.version(),
         "Nobody can read along. A machine on the network that poses as the database server",
         "would not be noticed, though, and would see everything, the password included.",
         "To close that: its certificate file (a self signed one will do) and the first",
         "protection in bash setup.sh. README, Where the database is.")
if tls is not None:
    tls.close()

# ── 4. The connection Odoo will make ──────────────────────────────────────
import psycopg2  # noqa: E402  (after the checks that need no driver)


def connect(database="postgres"):
    # As Odoo and psql will connect: the mode, and the authority file only
    # when the certificate is checked.
    settings = {"sslmode": MODE}
    if MODE == "verify-full":
        settings["sslrootcert"] = CA
    connection = psycopg2.connect(
        host=HOST, port=PORT, user=ROLE, password=PASSWORD, dbname=database,
        connect_timeout=10, application_name="ephem-check", **settings)
    connection.autocommit = True
    return connection


def one(connection, sql, args=None):
    with connection.cursor() as cursor:
        cursor.execute(sql, args)
        return cursor.fetchone()


try:
    main = connect()
except psycopg2.OperationalError as error:
    text = " ".join(str(error).split())
    if "does not match host name" in text or "certificate" in text and "name" in text:
        refuse("the certificate is not issued to %s (it names: %s)" % (HOST, ", ".join(names) or "nothing readable"),
               "DB_HOST in .env must be a name written in the certificate. Run bash setup.sh with that",
               "name (and the server's address when no DNS knows the name).")
    elif "password authentication failed" in text:
        refuse("the database server rejects the password of role %s" % ROLE,
               "DB_PASSWORD in .env must be the password of that role on the database server.",
               "Either type the right one in bash setup.sh, or set the one of .env on that server:",
               "    ALTER ROLE \"%s\" PASSWORD '...';" % ROLE)
    elif "no pg_hba.conf entry" in text:
        refuse("the database server does not let this server in: %s" % text.split("FATAL:")[-1].strip(),
               "pg_hba.conf there needs, with the address named above:",
               "    %s  all  %s  ADDRESS/32  scram-sha-256" % (HBA_KIND, ROLE),
               "(\"all\" databases: ePHEM also uses the one named postgres, see the request page:",
               " bash scripts/external-db.sh request)",
               *(("If that server lets this one in over an encrypted connection only (a hostssl line),",
                  "run bash setup.sh and choose an encrypted connection.") if MODE == "disable" else ()))
    elif 'database "postgres" does not exist' in text:
        refuse("the database server has no database named postgres",
               "Odoo creates its databases from it and listens there for live updates (chat).")
    else:
        refuse("the connection is refused: %s" % text)
    finish()

if MODE == "disable":
    ok("logged in as %s (not encrypted)" % ROLE)
elif not main.info.ssl_in_use:
    refuse("the connection is not encrypted")
elif MODE == "require":
    ok("logged in as %s over the encrypted connection (certificate not checked)" % ROLE)
else:
    ok("logged in as %s over the checked connection (certificate issued to %s)" % (ROLE, HOST))

version = int(one(main, "SHOW server_version_num")[0])
major = version // 10000
try:
    dump = subprocess.run(["pg_dump", "--version"], capture_output=True, text=True, timeout=20).stdout
    dump_major = int(re.search(r"(\d+)(\.\d+)?\s*(\(|$)", dump.strip()).group(1))
except (OSError, AttributeError, ValueError, subprocess.SubprocessError):
    dump_major = None
if major < MIN_SERVER:
    refuse("PostgreSQL %d there: ePHEM needs version %d or later" % (major, MIN_SERVER))
elif dump_major and major > dump_major:
    refuse("PostgreSQL %d there, and this app image's backup tool is version %d: it cannot dump a newer server"
           % (major, dump_major), "Update the app image first (bash manage.sh), or use PostgreSQL %d." % dump_major)
else:
    ok("PostgreSQL %d (backups from here use pg_dump %s)" % (major, dump_major or "?"))

# ── 5. The role: enough to work, nothing more ─────────────────────────────
superuser, createrole, replication, bypassrls, createdb = one(
    main, "SELECT rolsuper, rolcreaterole, rolreplication, rolbypassrls, rolcreatedb"
          "  FROM pg_roles WHERE rolname = current_user")
too_much = [word for flag, word in ((superuser, "SUPERUSER"), (createrole, "CREATEROLE"),
                                    (replication, "REPLICATION"), (bypassrls, "BYPASSRLS")) if flag]
with main.cursor() as cursor:
    cursor.execute(
        "SELECT rolname FROM pg_roles"
        " WHERE rolname IN ('pg_read_server_files', 'pg_write_server_files', 'pg_execute_server_program',"
        "                   'pg_read_all_data', 'pg_write_all_data', 'rds_superuser', 'azure_pg_admin',"
        "                   'cloudsqlsuperuser')"
        "   AND pg_has_role(current_user, oid, 'MEMBER') ORDER BY 1")
    too_much += ["member of " + row[0] for row in cursor.fetchall()]
if too_much:
    refuse("role %s can do too much on that server: %s" % (ROLE, ", ".join(too_much)),
           "Whoever takes over an ePHEM addon would hold those rights on the whole database server.",
           "ePHEM needs a role of its own with LOGIN and CREATEDB and nothing else:",
           "    CREATE ROLE \"name\" LOGIN CREATEDB NOSUPERUSER NOCREATEROLE NOREPLICATION NOBYPASSRLS;")
elif not createdb:
    refuse("role %s cannot create databases" % ROLE,
           "ePHEM creates one database per tenant and owns it:  ALTER ROLE \"%s\" CREATEDB;" % ROLE)
else:
    ok("role %s: LOGIN and CREATEDB, no administrator right" % ROLE)

mine, others = one(
    main, "SELECT count(*) FILTER (WHERE datdba = r.oid), count(*) FILTER (WHERE datdba <> r.oid)"
          "  FROM pg_database d, pg_roles r"
          " WHERE r.rolname = current_user AND NOT d.datistemplate AND d.datname <> 'postgres'")
if others:
    note("%d database(s) of ePHEM there, and %d that belong to other roles: ePHEM never lists,"
         " backs up or touches those" % (mine, others))
else:
    note("%d database(s) of ePHEM there, none of anyone else" % mine)

# ── 6. Live updates: chat, notifications, the bell ────────────────────────
# Odoo keeps one connection open on the database named postgres and LISTENs
# on it; every message is announced with NOTIFY. The same thing here, on a
# channel of our own: one connection listens, another one notifies. A pooler
# in transaction mode (PgBouncer) hands the listening connection to someone
# else as soon as the LISTEN is done, and the announcement never arrives.
channel = "ephem_check_" + secrets.token_hex(6)
token = secrets.token_hex(8)
listener = connect()
with listener.cursor() as cursor:
    cursor.execute('LISTEN "%s"' % channel)
one(main, "SELECT pg_notify(%s, %s)", (channel, token))
heard = False
deadline = time.time() + 6
while not heard and time.time() < deadline:
    if select.select([listener], [], [], max(0.0, deadline - time.time()))[0]:
        listener.poll()
        while listener.notifies:
            got = listener.notifies.pop(0)
            heard = heard or (got.channel == channel and got.payload == token)
listener.close()
if heard:
    ok("live updates work: a notification sent on one connection arrives on another (LISTEN and NOTIFY)")
else:
    refuse("live updates would not work: a notification sent on one connection never arrives on another",
           "Chat messages and notifications would show only after a page reload. The usual cause is a",
           "connection pooler in transaction mode between ePHEM and PostgreSQL (PgBouncer with",
           "pool_mode = transaction). Give ePHEM the PostgreSQL port itself, or a session mode pool.")

try:
    with open("/proc/sys/net/ipv4/tcp_keepalive_time", encoding="ascii") as handle:
        idle = int(handle.read().strip())
    if idle > 300:
        warn("idle database connections send their first keepalive after %d seconds" % idle,
             "The connection that waits for live updates is silent for hours: a firewall between the",
             "servers drops it without a word, and chat stops. Run bash setup.sh (it sets 60 seconds).")
    else:
        ok("idle connections send a keepalive every %d seconds, so a firewall does not drop the one chat waits on" % idle)
except (OSError, ValueError):
    pass

# ── 7. Fit to work on ─────────────────────────────────────────────────────
limit = int(one(main, "SHOW max_connections")[0])
if limit < 40:
    warn("the database server accepts %d connections in all: Odoo's workers and jobs can use more" % limit,
         "Ask for max_connections = 100 or more.")

times = []
for _ in range(15):
    start = time.perf_counter()
    one(main, "SELECT 1")
    times.append((time.perf_counter() - start) * 1000)
delay = sorted(times)[len(times) // 2]
if delay > 5:
    warn("each query takes %.1f ms to go there and back: a page makes hundreds, so pages will be slow" % delay,
         "The database server belongs in the same site, on the same network, as this one.")
else:
    ok("%.1f ms there and back per query" % delay)

skew = abs(float(one(main, "SELECT extract(epoch FROM clock_timestamp())")[0]) - time.time())
if skew > 120:
    warn("the clocks of the two servers are %d seconds apart: set both by a time server (NTP)" % skew)

with main.cursor() as cursor:
    cursor.execute("SELECT name FROM pg_available_extensions WHERE name IN ('pg_trgm', 'unaccent')")
    available = {row[0] for row in cursor.fetchall()}
if "pg_trgm" not in available:
    refuse("the extension pg_trgm is not installed on the database server",
           "ePHEM's searches need it. Debian and Ubuntu: the postgresql-contrib package;",
           "a managed service: allow the extension for the role.")
if "unaccent" not in available:
    warn("the extension unaccent is not installed on the database server (searches that ignore accents)")

if FULL and not refused:
    # The real thing, once: a database made the way ePHEM makes them, the two
    # extensions added by the role itself, then dropped.
    name = "ephem_check_" + secrets.token_hex(4)
    created = False
    try:
        one_off = main.cursor()
        one_off.execute('CREATE DATABASE "%s" TEMPLATE template0 ENCODING \'UTF8\'' % name)
        created = True
        inside = connect(name)
        problems = []
        for extension, needed in (("pg_trgm", True), ("unaccent", False)):
            if extension not in available:
                continue
            try:
                with inside.cursor() as cursor:
                    cursor.execute("CREATE EXTENSION IF NOT EXISTS %s" % extension)
            except psycopg2.Error as error:
                problems.append((extension, needed, " ".join(str(error).split())))
        inside.close()
        for extension, needed, text in problems:
            (refuse if needed else warn)(
                "role %s cannot add the extension %s to its own database: %s" % (ROLE, extension, text),
                "Its administrator has to allow it (PostgreSQL 13 and later let a database owner add",
                "it; a managed service lists the allowed extensions in its settings).")
        if not problems:
            ok("a database can be created, given the extensions ePHEM needs, and dropped (test database %s)" % name)
    except psycopg2.Error as error:
        refuse("a test database could not be created: %s" % " ".join(str(error).split()))
    finally:
        if created:
            try:
                # FORCE: a session pooler in between keeps its own connection
                # to the test database open after ours has closed.
                main.cursor().execute('DROP DATABASE IF EXISTS "%s" WITH (FORCE)' % name)
            except psycopg2.Error as error:
                warn("the test database %s could not be dropped: %s" % (name, " ".join(str(error).split())),
                     "Drop it by hand on the database server.")

main.close()
finish()
