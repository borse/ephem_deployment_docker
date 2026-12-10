#!/usr/bin/env python3
"""Logins of an Odoo database that open with a password everybody knows.

A database made by hand, or restored from a developer's machine, often still
has the login it started with: admin, password admin. On a server that
people reach from outside, that is an open door. This looks for it.

stdin: one line per user, as psql prints them, four fields separated by the
unit separator (byte 0x1f):

    login, t or f (an administrator), how many users there are in all,
    the stored password (a pbkdf2-sha512 hash, as Odoo keeps it)

For every user two passwords are tried: the login itself and "admin". For
an administrator a few more, the first ones anybody tries.

stdout: one line "open<TAB>login<TAB>WORD<TAB>t|f" for each login that
opens (WORD is the password that opened it; t for an administrator), then
one line "tested<TAB>N<TAB>TOTAL<TAB>UNREADABLE".

Nothing is changed and Odoo is not asked: the stored hash is worked out
again from the password, which is what Odoo does at sign-in. It runs in the
Odoo container (python3 -I -c), the rows on stdin, so that no hash is ever
on a command line. One try takes about a quarter of a second (600 000
rounds); the users are done side by side.
"""
import base64
import hashlib
import hmac
import os
import sys
from concurrent.futures import ThreadPoolExecutor

FOR_ALL = ["admin"]
FOR_ADMINS = ["odoo", "password", "123456", "12345678", "admin123", "changeme"]


def ab64(text):
    """passlib's base64: '.' for '+', no padding."""
    text = text.replace(".", "+")
    return base64.b64decode(text + "=" * (-len(text) % 4))


def opens_with(stored, words):
    """The word of `words` that opens `stored`, None for none, False when
    the stored value is not something this can read."""
    if stored.startswith("$pbkdf2-sha512$"):
        try:
            _, _, rounds, salt, want = stored.split("$")
            rounds, salt, want = int(rounds), ab64(salt), ab64(want)
        except (ValueError, TypeError):
            return False
        for word in words:
            got = hashlib.pbkdf2_hmac("sha512", word.encode("utf-8"), salt, rounds, len(want))
            if hmac.compare_digest(got, want):
                return word
        return None
    if stored.startswith("$"):
        return False            # another scheme, from a very old database
    # Not a hash at all: Odoo takes it as the password itself (and hashes it
    # at the next sign-in).
    return stored if stored in words else None


def look(row):
    login, admin, stored = row
    words = [login] + [w for w in FOR_ALL if w != login]
    if admin:
        words += [w for w in FOR_ADMINS if w != login]
    return login, admin, opens_with(stored, words)


def main():
    rows, total = [], 0
    for line in sys.stdin.buffer.read().decode("utf-8", "replace").split("\n"):
        parts = line.rstrip("\r").split("\x1f")
        if len(parts) != 4 or not parts[0] or not parts[3]:
            continue
        rows.append((parts[0], parts[1] == "t", parts[3]))
        if parts[2].isdigit():
            total = max(total, int(parts[2]))
    unreadable = 0
    with ThreadPoolExecutor(max_workers=min(8, (os.cpu_count() or 2))) as pool:
        for login, admin, word in pool.map(look, rows):
            if word is False:
                unreadable += 1
            elif word is not None:
                print("open\t%s\t%s\t%s" % (login, word, "t" if admin else "f"))
    print("tested\t%d\t%d\t%d" % (len(rows) - unreadable, max(total, len(rows)), unreadable))


if __name__ == "__main__":
    main()
