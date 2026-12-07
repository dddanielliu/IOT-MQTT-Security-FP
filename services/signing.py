"""Direction A, setting A2: message source verification with Ed25519.

The sensor signs every reading with its own private key. Subscribers hold only the public
key, so a subscriber (or the broker, or anyone who can publish on the topic) cannot produce
a valid signature. This proves the reading came from the holder of the sensor's signing
key, which an ACL or a password cannot do.

Signed fields: id, value, seq, ts. The canonical form is JSON with sorted keys and no
spaces, so the sender and the verifier hash exactly the same bytes.
"""
import base64
import json

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.serialization import load_pem_private_key, load_pem_public_key

SIGNED_FIELDS = ("id", "value", "seq", "ts")


def canonical(msg):
    return json.dumps({k: msg[k] for k in SIGNED_FIELDS}, sort_keys=True,
                      separators=(",", ":")).encode()


def load_private(path):
    with open(path, "rb") as f:
        return load_pem_private_key(f.read(), password=None)


def load_public(path):
    with open(path, "rb") as f:
        return load_pem_public_key(f.read())


def sign(msg, private_key):
    """Return a copy of msg with a base64 "sig" field over the signed fields."""
    out = dict(msg)
    out["sig"] = base64.b64encode(private_key.sign(canonical(msg))).decode()
    return out


def verify(msg, public_key):
    """Return (ok, reason)."""
    sig = msg.get("sig")
    if not isinstance(sig, str):
        return False, "unsigned"
    if any(k not in msg for k in SIGNED_FIELDS):
        return False, "missing_fields"
    try:
        public_key.verify(base64.b64decode(sig, validate=True), canonical(msg))
    except (InvalidSignature, ValueError):
        return False, "bad_signature"
    return True, "ok"
