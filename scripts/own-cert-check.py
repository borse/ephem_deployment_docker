#!/usr/bin/env python3
# ePHEM: an HTTPS certificate of your own, read and checked.
#
# Where Let's Encrypt cannot be used (a server the internet does not reach,
# or an organisation that issues its own certificates), nginx serves a
# certificate the administrator brings: the certificate, its key, and the
# chain of the authority that signed it. This reads those files and says
# whether nginx and the browsers will accept them, before anything changes.
#
# Run inside the certbot container, which carries Python and the cryptography
# library, by own_cert_check in scripts/nginx-lib.sh:
#
#     python3 -I -c "$(cat scripts/own-cert-check.py)" STAGE [DOMAIN ...] < files
#
# STAGE is the folder the result is written into (fullchain.pem and
# privkey.pem, the way nginx wants them), or "-" to check only. Each DOMAIN
# must be a name the certificate is for. The files arrive on standard input,
# one after the other, each as a line "EPHEM-FILE <bytes> <name>" followed by
# that many bytes: nothing of them is kept anywhere but in STAGE.
#
# The files may be given in any order and any split: PEM text or DER, the key
# with or without the certificate, the chain in its own file or after the
# certificate. What is sorted out here:
#   - which of the certificates belongs to the key (that one is the site's)
#   - the chain above it, in the order nginx needs, without the root
#
# Refused, with the reason in plain words (exit 10, nothing written):
#   no key, more than one, or one locked with a passphrase (nginx cannot ask)
#   no certificate that belongs to the key
#   a certificate that names no site, has expired or is not valid yet
#   a DOMAIN the certificate is not for
#   a key or a signature that browsers and nginx no longer accept
#
# Output: lines "key=value" (ok, name, names, end, end_date, days, issuer,
# chain, trust, fingerprint, note...), or "refused=" and "hint=" lines. Exit 0, 10 when
# refused, 3 when this script itself could not do its work.
import datetime
import os
import re
import sys
import warnings

warnings.simplefilter("ignore")     # the library's own remarks are not for the administrator


def say(key, value):
    # One line, and nothing in it a terminal would act on: names inside a
    # certificate and file names are whatever their author typed.
    text = "".join(ch for ch in " ".join(str(value).split()) if ch.isprintable() and ch != "\\")
    sys.stdout.write("%s=%s\n" % (key, text))


def refuse(text, *hints):
    say("refused", text)
    for hint in hints:
        say("hint", hint)
    sys.exit(10)


def failed(text):
    say("failed", text)
    sys.exit(3)


try:
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec, rsa
except Exception as exc:  # the image changed under us: say so, change nothing
    failed("the certificate library of the certbot container could not be loaded (%s)" % exc)

if len(sys.argv) < 2:
    failed("usage: own-cert-check.py STAGE|- [DOMAIN ...] < files")
STAGE = sys.argv[1]
DOMAINS = [d.strip().lower() for d in sys.argv[2:] if d.strip()]
NOW = datetime.datetime.now(datetime.timezone.utc)
UTC = datetime.timezone.utc


# ── The files ──────────────────────────────────
def read_files(data):
    files, pos = [], 0
    while pos < len(data):
        end = data.find(b"\n", pos)
        head = data[pos:end].decode("utf-8", "replace").split(" ", 2) if end >= 0 else []
        if len(head) != 3 or head[0] != "EPHEM-FILE" or not head[1].isdigit():
            failed("the files did not arrive whole")
        size = int(head[1])
        files.append((os.path.basename(head[2]) or "file", data[end + 1:end + 1 + size]))
        pos = end + 1 + size
    return files


PEM = re.compile(rb"-----BEGIN ([A-Z0-9 ]+)-----\n.*?\n-----END \1-----", re.S)


def locked(fname):
    refuse("The key in %s is locked with a passphrase, and nginx cannot ask for it." % fname,
           "Take the passphrase off, into a new file (it asks for the passphrase once):",
           "openssl pkey -in %s -out key-open.pem" % fname,
           "Then give key-open.pem in place of the locked one.")


def short(cert_name):
    """A name people recognise: the common name, else the organisation."""
    for oid in (x509.NameOID.COMMON_NAME, x509.NameOID.ORGANIZATION_NAME):
        found = cert_name.get_attributes_for_oid(oid)
        if found:
            return str(found[0].value)
    return cert_name.rfc4514_string() or "(no name)"


certs, keys, seen_other = [], [], []
FILES = read_files(sys.stdin.buffer.read())
if not FILES:
    refuse("No file was given.")
for fname, raw in FILES:
    if not raw.strip():
        refuse("%s is empty." % fname)
    # Text copied from a screen comes with spaces in front of its lines, and a
    # file from Windows with other line ends: neither changes what it says.
    text = b"\n".join(line.strip() for line in raw.replace(b"\r", b"\n").split(b"\n") if line.strip())
    blocks = list(PEM.finditer(text))
    if not blocks:
        # Not text: the binary form (DER) of a certificate or of a key.
        try:
            certs.append((x509.load_der_x509_certificate(raw), fname))
            continue
        except Exception:
            pass
        try:
            keys.append((serialization.load_der_private_key(raw, password=None), fname))
            continue
        except TypeError:
            locked(fname)
        except Exception:
            pass
        refuse("%s is not a certificate or a key this can read." % fname,
               "It reads text files (they start with -----BEGIN ...) and their binary form (DER).",
               "A .pfx or .p12 file holds both, locked: turn it into text first, then give all.pem:",
               "openssl pkcs12 -in FILE.pfx -out all.pem -noenc    (older openssl: -nodes)",
               "A .p7b file: openssl pkcs7 -print_certs -in FILE.p7b -out chain.pem")
    for match in blocks:
        label, block = match.group(1).decode(), match.group(0)
        if label in ("CERTIFICATE", "TRUSTED CERTIFICATE", "X509 CERTIFICATE"):
            try:
                certs.append((x509.load_pem_x509_certificate(
                    block.replace(label.encode(), b"CERTIFICATE")), fname))
            except Exception:
                refuse("A certificate in %s is damaged: it cannot be read." % fname,
                       "Copy the file itself from where your authority put it, not its text from a screen.")
        elif label.endswith("PRIVATE KEY"):
            if label.startswith("ENCRYPTED") or b"ENCRYPTED" in block[:200]:
                locked(fname)
            try:
                keys.append((serialization.load_pem_private_key(block, password=None), fname))
            except TypeError:
                locked(fname)
            except Exception:
                refuse("The key in %s is damaged or of a kind this cannot read." % fname)
        else:
            seen_other.append((label, fname))

# The same key or certificate given twice (in two files) counts once.
SPKI = (serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)


def public_of(thing):
    return thing.public_key().public_bytes(*SPKI)


unique_keys = {}
for key, fname in keys:
    unique_keys.setdefault(public_of(key), (key, fname))
unique_certs = {}
for cert, fname in certs:
    unique_certs.setdefault(cert.public_bytes(serialization.Encoding.DER), (cert, fname))
certs = list(unique_certs.values())

if not unique_keys:
    hints = []
    if any(label == "CERTIFICATE REQUEST" for label, _ in seen_other):
        hints.append("One of the files is a certificate request (CSR): that is what was sent to the authority.")
    refuse("No key was found in the file(s) given: %s." % ", ".join(n for n, _ in FILES),
           "The key is the file made together with the request to the authority; it starts with",
           "-----BEGIN PRIVATE KEY----- (or RSA / EC PRIVATE KEY) and never left your side.", *hints)
if len(unique_keys) > 1:
    refuse("%d different keys were found (%s): which one is meant cannot be told."
           % (len(unique_keys), ", ".join(sorted({f for _, f in unique_keys.values()}))),
           "Give the one key that belongs to the certificate.")
if not certs:
    refuse("No certificate was found in the file(s) given: %s." % ", ".join(n for n, _ in FILES),
           "The certificate is what the authority sent back; it starts with -----BEGIN CERTIFICATE-----.")
(KEY_PUBLIC, (KEY, KEY_FILE)), = unique_keys.items()


# ── Which certificate is the site's ────────────
def names_of(cert):
    try:
        ext = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName)
    except x509.ExtensionNotFound:
        return []
    return [n.lower() for n in ext.value.get_values_for_type(x509.DNSName)]


def starts(cert):
    return getattr(cert, "not_valid_before_utc", None) or cert.not_valid_before.replace(tzinfo=UTC)


def ends(cert):
    return getattr(cert, "not_valid_after_utc", None) or cert.not_valid_after.replace(tzinfo=UTC)


def issued_by(child, parent):
    if child.issuer != parent.subject:
        return False
    try:
        child.verify_directly_issued_by(parent)
    except AttributeError:      # an older library: the names have to do
        return True
    except Exception:
        return False
    return True


def covers(name, domain):
    """A name of a certificate covers a domain: the same, or *.rest for one label."""
    if name == domain:
        return True
    return name.startswith("*.") and "." in domain and domain.split(".", 1)[1] == name[2:]


mine = [c for c, _ in certs if public_of(c) == KEY_PUBLIC]
if not mine:
    listed = "; ".join(", ".join(names_of(c)) or short(c.subject) for c, _ in certs)
    refuse("The key (%s) does not belong to any certificate in these files." % KEY_FILE,
           "The certificate(s) given are for: %s." % listed,
           "A key belongs to one request: give the key that was made with the request for this",
           "certificate, or ask the authority for a certificate for the key you hold.")
NOTES = []
mine.sort(key=ends, reverse=True)
LEAF = mine[0]
if len(mine) > 1:
    NOTES.append("%d certificates for this key were given: the one that ends last is used." % len(mine))

NAMES = names_of(LEAF)
if not NAMES:
    refuse("The certificate (%s) names no site: browsers refuse it." % short(LEAF.subject),
           "A certificate must list its domain as a \"subject alternative name\". Ask the authority",
           "for one that lists the domain (in a request: subjectAltName = DNS:your.domain).")
if ends(LEAF) <= NOW:
    refuse("The certificate for %s expired on %s." % (NAMES[0], ends(LEAF).strftime("%Y-%m-%d")),
           "Ask the authority for a new one.")
if starts(LEAF) > NOW:
    refuse("The certificate for %s is valid only from %s, and this server's clock says %s."
           % (NAMES[0], starts(LEAF).strftime("%Y-%m-%d %H:%M UTC"), NOW.strftime("%Y-%m-%d %H:%M UTC")),
           "Check the clock of this server (timedatectl), or wait until then.")
missing = [d for d in DOMAINS if not any(covers(n, d) for n in NAMES)]
if missing:
    refuse("The certificate is not for %s." % ", ".join(missing),
           "It is for: %s." % ", ".join(NAMES),
           "A name with a star covers one level only: *.example.org covers a.example.org,",
           "not example.org itself and not a.b.example.org.")
if isinstance(KEY, rsa.RSAPrivateKey) and KEY.key_size < 2048:
    refuse("The key has %d bits: browsers and nginx refuse RSA keys under 2048." % KEY.key_size,
           "Make a new key and request (2048 bits or more) and ask the authority again.")
if not isinstance(KEY, (rsa.RSAPrivateKey, ec.EllipticCurvePrivateKey)):
    NOTES.append("The key is neither RSA nor ECDSA: many browsers cannot open a site with such a key.")


def weak_signature(cert):
    algo = cert.signature_hash_algorithm
    return algo is not None and algo.name.lower() in ("md5", "sha1")


if weak_signature(LEAF):
    refuse("The certificate is signed with %s: browsers and nginx refuse it."
           % LEAF.signature_hash_algorithm.name.upper(),
           "Ask the authority for one signed with SHA-256 or better.")

# ── The chain above it ─────────────────────────
others = [c for c, _ in certs if c is not LEAF and public_of(c) != KEY_PUBLIC]
chain, top = [LEAF], LEAF
while top.issuer != top.subject:
    parent = next((c for c in others if c not in chain and issued_by(top, c)), None)
    if parent is None:
        break
    chain.append(parent)
    top = parent
SELF_SIGNED = LEAF.issuer == LEAF.subject
ROOT_GIVEN = len(chain) > 1 and top.issuer == top.subject
# nginx sends the chain without the root: a browser has the root, or it does
# not trust it however often it is sent.
SERVED = chain[:-1] if ROOT_GIVEN else chain
for link in SERVED[1:]:
    if ends(link) <= NOW:
        refuse("The authority's certificate \"%s\" in the chain expired on %s."
               % (short(link.subject), ends(link).strftime("%Y-%m-%d")),
               "Ask the authority for its current chain file.")
    if weak_signature(link):
        refuse("The authority's certificate \"%s\" is signed with %s: browsers refuse the chain."
               % (short(link.subject), link.signature_hash_algorithm.name.upper()))
left_out = [c for c in others if c not in chain]
if left_out:
    NOTES.append("%d certificate(s) in the files are not part of this chain and were left out (%s)."
                 % (len(left_out), ", ".join(short(c.subject) for c in left_out[:3])))


# ── Whether browsers know the authority ────────
def public_roots():
    paths = []
    try:
        import certifi
        paths.append(certifi.where())
    except Exception:
        pass
    paths.append("/etc/ssl/certs/ca-certificates.crt")
    for path in paths:
        try:
            data = open(path, "rb").read()
        except OSError:
            continue
        roots = []
        for match in PEM.finditer(data.replace(b"\r", b"")):
            try:
                roots.append(x509.load_pem_x509_certificate(match.group(0)))
            except Exception:
                pass
        if roots:
            return roots
    return []


ISSUER = short(LEAF.issuer)     # who issued the certificate itself
ABOVE = short(top.issuer)       # where the chain that was given ends
if SELF_SIGNED:
    TRUST = "selfsigned"
    NOTES.append("It is self signed: browsers warn about it, unless the computers of your users"
                 " are told to trust this certificate.")
else:
    roots = public_roots()
    known = any(r.public_bytes(serialization.Encoding.DER) == top.public_bytes(serialization.Encoding.DER)
                or issued_by(top, r) for r in roots)
    if known:
        TRUST = "public"
    elif not roots:
        TRUST = "unknown"
    elif ROOT_GIVEN or len(chain) > 1:
        # The authority's own certificates came with it: an authority of the
        # organisation's own, which browsers learn about from its IT.
        TRUST = "private"
        NOTES.append("It comes from \"%s\", an authority browsers do not know by themselves:"
                     " the computers of your users must trust it (your organisation's IT sees to that)."
                     % ABOVE)
    else:
        # The certificate alone. From a public authority this is the usual
        # mistake: its chain file was left out, and phones and apps refuse.
        TRUST = "unknown"
        NOTES.append("Only the certificate itself was given, and its issuer, \"%s\", is not an authority"
                     " browsers know by themselves. If your authority gave a chain file (also called"
                     " intermediate or ca-bundle), give it too: without it some browsers and apps refuse"
                     " the site. If \"%s\" is your organisation's own root, the computers of your users"
                     " must trust it." % (ISSUER, ISSUER))

DAYS = int((ends(LEAF) - NOW).total_seconds() // 86400)
if DAYS < 30:
    NOTES.append("It expires in %d day(s), on %s: ask the authority for the next one now."
                 % (DAYS, ends(LEAF).strftime("%Y-%m-%d")))

# ── The result ─────────────────────────────────
# The folder it is kept in: its first name, a star spelled out.
STORE = NAMES[0]
STORE = "wildcard." + STORE[2:] if STORE.startswith("*.") else STORE
STORE = re.sub(r"[^a-z0-9.-]", "-", STORE).strip(".-") or "certificate"

if STAGE != "-":
    try:
        os.makedirs(STAGE, mode=0o755, exist_ok=True)
        with open(os.path.join(STAGE, "fullchain.pem"), "wb") as out:
            for link in SERVED:
                out.write(link.public_bytes(serialization.Encoding.PEM))
        os.chmod(os.path.join(STAGE, "fullchain.pem"), 0o644)
        fd = os.open(os.path.join(STAGE, "privkey.pem"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as out:
            out.write(KEY.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                        serialization.NoEncryption()))
    except OSError as exc:
        failed("the files could not be written into %s (%s)" % (STAGE, exc))

say("ok", 1)
say("name", STORE)
say("names", " ".join(NAMES))
say("end", int(ends(LEAF).timestamp()))
say("end_date", ends(LEAF).strftime("%Y-%m-%d"))
say("days", DAYS)
say("issuer", ISSUER)
say("chain", len(SERVED))
say("trust", TRUST)
say("fingerprint", LEAF.fingerprint(hashes.SHA256()).hex())
for note in NOTES:
    say("note", note)
