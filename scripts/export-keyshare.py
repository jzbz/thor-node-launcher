"""Reads the TSS keyshares inside the bifrost container, for export-keyshare.sh.

  list <pubkey>...   print "<pubkey> <format> <suffix> <sha256>" for the ECDSA and EdDSA
                     keyshares of each given vault, format encrypted, plain, unreadable or
                     missing (the reason goes to stderr), sha256 of the plaintext or none;
                     refuses a vault that is not retiring or inactive
  export <pubkey>    check its vault again, then write that keyshare's plaintext JSON to
                     stdout; refuses a tty

The seed phrase is read from the mounted secret file and never leaves this process.
Errors name the file and the failure, never key material.
"""

import glob
import hashlib
import http.client
import json
import os
import re
import sys
import urllib.error
import urllib.request

HOME = "/root/.thornode"
PREFIX = "localstate-"
SUFFIX = ".json"

# At-rest encryption of thornode 3.20.0 and later (bifrost/p2p/storage/keyshare_crypto.go):
# "TKE\x01" || 24-byte nonce || ciphertext || 16-byte tag, XChaCha20-Poly1305 with key
# sha256("<seed phrase>+4"). Older bifrost writes plain JSON. A new format would show up here
# as unreadable keyshares.
MAGIC = b"TKE\x01"
NONCE_SIZE = 24
TAG_SIZE = 16
SALT = 4

# Same length on every node, so files of one vault from different nodes share their name.
# Longer only when two keyshares on this node would share it.
MIN_SUFFIX = 6

# A recovery is for vaults on their way out. A retiring vault still signs its migration outbounds
# until it is drained, a risk the recovery accepts to reach its funds. An active vault, or one that
# is about to be (an InitVault becomes the next active vault), is refused, and so is any other
# status.
RECOVERABLE = ("RetiringVault", "InactiveVault")


def fail(msg):
    sys.stderr.write("export-keyshare: %s\n" % msg)
    sys.exit(1)


def at_rest_key():
    path = os.environ.get("SIGNER_SEED_PHRASE_FILE", "")
    if not path:
        raise ValueError("SIGNER_SEED_PHRASE_FILE is not set in the bifrost container")
    try:
        with open(path, "rb") as f:
            # common.GetSignerSeedPhrase trims with strings.TrimSpace; for any phrase bifrost
            # accepts, str.strip gives the same result
            phrase = f.read().decode("utf-8").strip()
    except (OSError, UnicodeDecodeError):
        raise ValueError("cannot read the seed phrase file")
    return hashlib.sha256(("%s+%d" % (phrase, SALT)).encode("utf-8")).digest()


def read_keyshare(pubkey):
    """Returns (format, plaintext JSON bytes) of one keyshare, checked to be the keyshare of pubkey."""
    with open(os.path.join(HOME, PREFIX + pubkey + SUFFIX), "rb") as f:
        data = f.read()
    fmt = "plain"
    if data.startswith(MAGIC):
        fmt = "encrypted"
        try:
            from Crypto.Cipher import ChaCha20_Poly1305  # pycryptodome, shipped in the thornode image
        except ImportError:
            raise ValueError("this bifrost image has no XChaCha20-Poly1305 support (pycryptodome)")
        body = data[len(MAGIC) :]
        if len(body) < NONCE_SIZE + TAG_SIZE:
            raise ValueError("encrypted file is truncated")
        nonce, ciphertext, tag = body[:NONCE_SIZE], body[NONCE_SIZE:-TAG_SIZE], body[-TAG_SIZE:]
        try:
            data = ChaCha20_Poly1305.new(key=at_rest_key(), nonce=nonce).decrypt_and_verify(ciphertext, tag)
        except ValueError as e:
            if "MAC check failed" in str(e):
                raise ValueError("decryption failed: wrong seed phrase or corrupt file")
            raise
    try:
        state = json.loads(data)
    except ValueError:
        raise ValueError("not a keyshare file (%s JSON does not parse)" % fmt)
    if not isinstance(state, dict) or state.get("pub_key") != pubkey:
        raise ValueError("not a keyshare file (pub_key does not match the file name)")
    return fmt, data


def pubkeys():
    names = sorted(os.path.basename(p) for p in glob.glob(os.path.join(HOME, PREFIX + "*" + SUFFIX)))
    # bech32 pubkeys only: the names are passed back as arguments and split on spaces
    return [k for k in (n[len(PREFIX) : -len(SUFFIX)] for n in names) if re.fullmatch("[a-z0-9]+", k)]


def suffixes(keys):
    """Shortest suffix of each key, at least MIN_SUFFIX long, that no other key ends with."""
    out = {}
    for k in keys:
        n = MIN_SUFFIX
        while n < len(k) and any(o != k and o.endswith(k[-n:]) for o in keys):
            n += 1
        out[k] = k[-n:]
    return out


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """The vault status comes from the node's own thornode only: a redirect is an error."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def vault_of(pubkey):
    """The vault of a vault pubkey (ECDSA, EdDSA or FROST) from the thornode API, None if it has none."""
    api = os.environ.get("CHAIN_API", "").rstrip("/")
    if not api:
        fail("CHAIN_API is not set in the bifrost container: cannot check the vault status")
    if "://" not in api:
        api = "http://" + api
    # straight to the node's own thornode, never through a proxy from the environment
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect)
    try:
        with opener.open("%s/thorchain/vault/%s" % (api, pubkey), timeout=30) as r:
            vault = json.load(r)
    except urllib.error.HTTPError as e:
        # thornode answers 400 (404 on some versions) for an unknown or malformed pubkey; any
        # other answer, such as a 404 from a wrong route, is an error
        try:
            body = e.read(4096).decode("utf-8", "replace")
        except (OSError, http.client.HTTPException):
            body = ""
        if e.code in (400, 404) and ("vault not found" in body or "invalid pubkey" in body):
            return None
        fail("cannot check the vault status of %s at %s: HTTP %d" % (pubkey, api, e.code))
    except (OSError, ValueError, http.client.HTTPException) as e:
        fail("cannot check the vault status of %s at %s: %s" % (pubkey, api, e))
    if not isinstance(vault, dict):
        fail("unexpected answer from the thornode API at %s for %s" % (api, pubkey))
    return vault


def vault_keyshares(pubkey):
    """The ECDSA and EdDSA keyshares of the vault of pubkey. Fails unless the vault is recoverable:
    enough exports of an active vault would let whoever collects them rebuild its key and spend its
    funds."""
    vault = vault_of(pubkey)
    # fail closed: a pubkey thornode does not know cannot be checked
    if vault is None:
        fail("%s is not a vault on this thornode: check VAULT" % pubkey)
    status = vault.get("status")
    if status not in RECOVERABLE:
        fail(
            "vault %s is %s: only the keyshares of a retiring or inactive vault are exported"
            % (pubkey, status or "without a status")
        )
    if pubkey == vault.get("pub_key_frost"):
        fail("%s is the FROST key of a vault: XMR FROST keyshares are not exported, name its pub_key" % pubkey)
    pair = [p for p in (vault.get("pub_key"), vault.get("pub_key_eddsa")) if p]
    if pubkey not in pair or not all(isinstance(p, str) and re.fullmatch("[a-z0-9]+", p) for p in pair):
        fail("unexpected vault record from the thornode API for %s" % pubkey)
    return pair


def list_keyshares(wanted):
    # never all keyshares: only those of the vaults named for the recovery
    if not wanted:
        fail("no keyshare requested")
    pairs = []
    for w in dict.fromkeys(wanted):
        pair = vault_keyshares(w)
        # the other key of the vault is checked too, so the prompt lists only keyshares that export
        for k in pair:
            if k != w and sorted(vault_keyshares(k)) != sorted(pair):
                fail("thornode maps %s and %s to different vaults" % (w, k))
        pairs += pair
    wanted = list(dict.fromkeys(pairs))
    keys = pubkeys()
    if not keys:
        fail("no keyshare files (%s*%s) in %s" % (PREFIX, SUFFIX, HOME))
    missing = [k for k in wanted if k not in keys]
    for k in missing:
        sys.stderr.write("export-keyshare: this node has no keyshare for %s\n" % k)
    want = set(wanted)
    selected = [k for k in keys if k in want]
    if not selected:
        fail("none of the requested keyshares is on this node")
    # suffixes over every file, so names do not depend on the selection
    names = suffixes(keys)
    for k in missing:
        print("%s missing none none" % k)
    for k in selected:
        # the digest lets the caller check that the export arrived whole
        try:
            fmt, data = read_keyshare(k)
            digest = hashlib.sha256(data).hexdigest()
        except (OSError, ValueError) as e:
            sys.stderr.write("export-keyshare: cannot read %s%s%s: %s\n" % (PREFIX, k, SUFFIX, e))
            fmt, digest = "unreadable", "none"
        print("%s %s %s %s" % (k, fmt, names[k], digest))


def export_keyshare(pubkey):
    if pubkey not in pubkeys():
        fail("no keyshare file for %s" % pubkey)
    if sys.stdout.isatty():
        fail("refusing to write a plaintext keyshare to a terminal")
    # again: the vault can change status while the operator is at the prompt
    vault_keyshares(pubkey)
    try:
        _, data = read_keyshare(pubkey)
    except (OSError, ValueError) as e:
        fail("%s%s%s: %s" % (PREFIX, pubkey, SUFFIX, e))
    sys.stdout.buffer.write(data)
    sys.stdout.buffer.flush()


def main(argv):
    if argv[:1] == ["list"]:
        list_keyshares(argv[1:])
    elif len(argv) == 2 and argv[0] == "export":
        export_keyshare(argv[1])
    else:
        fail("usage: list <pubkey>... | export <pubkey>")


if __name__ == "__main__":
    main(sys.argv[1:])
