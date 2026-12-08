#!/usr/bin/env python3
"""ePHEM: do live updates (chat, notifications) arrive? Asked from outside.

    python3 scripts/sectest/chat_probe.py http://SERVER DATABASE LOGIN PASSWORD [http://SERVER:8072]

The last one only to stand in for the proxy of proxy mode, which sends
/websocket to Odoo's port 8072 and the rest to 8069: the address of the
websocket, when it is not the one of the pages.

Logs in, opens the websocket the browser opens, posts one message in a
channel made for the test over plain HTTP, and waits for it to arrive on the
websocket. The message goes in through a web worker and comes out through
the live update process: the only way from one to the other is PostgreSQL
(NOTIFY, then LISTEN on the database named postgres). So this fails when a
connection pooler, a pg_hba.conf rule or a dropped idle connection has cut
that path, and when the proxy in front does not pass /websocket on.

Leaves one channel named "probe ..." behind. Python 3.8, no package.
Exit 0 = arrived, 1 = did not.
"""
import base64
import json
import os
import socket
import ssl
import struct
import sys
import time
import urllib.request
from urllib.parse import urlparse

if len(sys.argv) not in (5, 6):
    sys.exit(__doc__)
URL, DATABASE, LOGIN, PASSWORD = sys.argv[1].rstrip("/"), sys.argv[2], sys.argv[3], sys.argv[4]
WAIT = 20
target = urlparse(sys.argv[5].rstrip("/") if len(sys.argv) == 6 else URL)   # where the websocket is
secure = target.scheme == "https"
port = target.port or (443 if secure else 80)
unverified = ssl.create_default_context()
unverified.check_hostname = False
unverified.verify_mode = ssl.CERT_NONE       # a test server's certificate is its own

cookie = ""


def rpc(path, params):
    """One JSON-RPC call with the session cookie; keeps the cookie it is given."""
    global cookie
    request = urllib.request.Request(
        URL + path, data=json.dumps({"jsonrpc": "2.0", "method": "call", "params": params}).encode(),
        headers={"Content-Type": "application/json", "Cookie": cookie})
    with urllib.request.urlopen(request, timeout=60, context=unverified if secure else None) as answer:
        for header in answer.headers.get_all("Set-Cookie") or []:
            if header.startswith("session_id="):
                cookie = header.split(";")[0]
        body = json.load(answer)
    if body.get("error"):
        sys.exit("✗ %s failed: %s" % (path, body["error"].get("data", {}).get("message") or body["error"]))
    return body.get("result")


def call(model, method, *args, **kwargs):
    return rpc("/web/dataset/call_kw/%s/%s" % (model, method),
               {"model": model, "method": method, "args": list(args), "kwargs": kwargs})


def send(sock, text):
    """One masked text frame, as a browser sends it."""
    data = text.encode()
    mask = os.urandom(4)
    head = b"\x81"
    if len(data) < 126:
        head += struct.pack("!B", 0x80 | len(data))
    else:
        head += struct.pack("!BH", 0x80 | 126, len(data))
    sock.sendall(head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))


def read_exact(sock, count):
    data = b""
    while len(data) < count:
        part = sock.recv(count - len(data))
        if not part:
            raise ConnectionError("the websocket was closed")
        data += part
    return data


def receive(sock):
    """The next frame: (opcode, payload)."""
    first, second = read_exact(sock, 2)
    length = second & 0x7F
    if length == 126:
        length = struct.unpack("!H", read_exact(sock, 2))[0]
    elif length == 127:
        length = struct.unpack("!Q", read_exact(sock, 8))[0]
    return first & 0x0F, read_exact(sock, length)


uid = (rpc("/web/session/authenticate", {"db": DATABASE, "login": LOGIN, "password": PASSWORD}) or {}).get("uid")
if not uid or not cookie:
    sys.exit("✗ could not log in to %s as %s" % (DATABASE, LOGIN))

# The channel first: a websocket is given the channels its user is in at the
# moment it subscribes.
token = "probe %d" % time.time_ns()
call("discuss.channel", "channel_create", token, None)
channel = call("discuss.channel", "search_read", [["name", "=", token]], ["id"], limit=1)[0]["id"]

# The websocket, as the browser opens it. No User-Agent: Odoo then skips its
# check of the page's version. Origin equal to Host: with another one Odoo
# takes the session for a foreign page and gives it no channel.
raw = socket.create_connection((target.hostname, port), timeout=15)
sock = unverified.wrap_socket(raw, server_hostname=target.hostname) if secure else raw
key = base64.b64encode(os.urandom(16)).decode()
sock.sendall(("GET /websocket HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
              "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\nOrigin: %s://%s\r\nCookie: %s\r\n\r\n"
              % (target.netloc, key, target.scheme, target.netloc, cookie)).encode())
answer = b""
while b"\r\n\r\n" not in answer:
    part = sock.recv(1)
    if not part:
        break
    answer += part
status = answer.split(b"\r\n")[0].decode(errors="replace")
if " 101 " not in status:
    sys.exit("✗ the websocket was not opened: %s (is /websocket passed on to Odoo's live update port?)" % status)
send(sock, json.dumps({"event_name": "subscribe", "data": {"channels": [], "last": 0}}))
time.sleep(2)                                 # the subscription is taken up

sent = time.time()
rpc("/mail/message/post", {"thread_model": "discuss.channel", "thread_id": channel,
                           "post_data": {"body": token + " hello", "message_type": "comment",
                                         "subtype_xmlid": "mail.mt_comment"}})

sock.settimeout(1)
frames = 0
while time.time() - sent < WAIT:
    try:
        opcode, payload = receive(sock)
    except socket.timeout:
        continue
    except ConnectionError as error:
        sys.exit("✗ %s before the message arrived" % error)
    if opcode == 0x9:                         # ping: nothing to answer in a test this short
        continue
    frames += 1
    if (token + " hello").encode() in payload:
        print("✓ live updates work: a message posted over HTTP arrived on the websocket after %d ms"
              % ((time.time() - sent) * 1000))
        sys.exit(0)
print("✗ the message did not arrive on the websocket within %d seconds (%d other frame(s) did)" % (WAIT, frames))
print("  Posted through a web worker, it reaches the live update process only through PostgreSQL:")
print("  on the server, bash scripts/external-db.sh check tells whether that path is open.")
sys.exit(1)
