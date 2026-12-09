#!/usr/bin/env python3
# ePHEM: when the database server's certificate ends.
#
# Run inside the Odoo container, whose environment holds where the database
# server is (PGHOST, PGPORT) and the certificate authority file its
# certificate is checked against (PGSSLROOTCERT):
#
#     docker compose exec -T odoo python3 -I - < scripts/db-cert-expiry.py
#
# Prints one line and exits 0: the end of the certificate's validity in
# seconds since 1970, then the server it asked (name and port), so that the
# answer of a container still set for an earlier server is not taken for the
# present one's. Prints nothing and exits 1 for anything else: no answer, no
# TLS, a certificate the authority file does not vouch for. It only looks:
# no login, nothing is sent after the TLS handshake. db_cert_refresh
# (scripts/stack-lib.sh) keeps the answer, and the menu and the nightly backup
# warn from it before an expired certificate stops Odoo. What is wrong with a
# server is the work of scripts/external-db-check.py, not of this file.
import os
import socket
import ssl
import struct
import sys

try:
    host = os.environ["PGHOST"]
    port = int(os.environ.get("PGPORT") or 5432)
    trust = ssl.create_default_context(cafile=os.environ["PGSSLROOTCERT"])
    # The name is checked by libpq on every connection of Odoo; here only the
    # chain matters, as in the check.
    trust.check_hostname = False
    with socket.create_connection((host, port), timeout=8) as sock:
        sock.settimeout(8)
        # PostgreSQL starts in clear and switches to TLS on request.
        sock.sendall(struct.pack("!ii", 8, 80877103))
        if sock.recv(1) != b"S":
            sys.exit(1)
        with trust.wrap_socket(sock) as tls:
            print(int(ssl.cert_time_to_seconds(tls.getpeercert()["notAfter"])), host, port)
except (KeyError, ValueError, OSError, ssl.SSLError):
    sys.exit(1)
