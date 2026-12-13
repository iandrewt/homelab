import base64
import hashlib
import json

import cbor2
import pytest
from broker import assertion, statement
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec

RP_ID = "d111111abcdef8.cloudfront.net"
ORIGIN = f"https://{RP_ID}"
TEXT = statement.management(request="r1", user="u-1", permission_set="ManagementAdministrator",
                            account="management", until="2026-12-12T05:00:00Z")
UP, UV, BE = 0x01, 0x04, 0x08


def _b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


class Key:
    """A YubiKey as a browser reports its assertion."""

    def __init__(self):
        self.private = ec.generate_private_key(ec.SECP256R1())
        numbers = self.private.public_key().public_numbers()
        self.id = b"credential-1"
        self.cose = cbor2.dumps({1: 2, 3: -7, -1: 1, -2: numbers.x.to_bytes(32, "big"),
                                 -3: numbers.y.to_bytes(32, "big")})

    def assert_(self, text: str, flags: int = UP | UV, counter: int = 7, **client) -> dict:
        data = {"type": "webauthn.get", "challenge": _b64(statement.challenge(text)), "origin": ORIGIN, **client}
        client_data = json.dumps(data).encode()
        authenticator = hashlib.sha256(RP_ID.encode()).digest() + bytes([flags]) + counter.to_bytes(4, "big")
        signature = self.private.sign(authenticator + hashlib.sha256(client_data).digest(), ec.ECDSA(hashes.SHA256()))
        return {"id": _b64(self.id), "rawId": _b64(self.id), "type": "public-key", "response": {
            "clientDataJSON": _b64(client_data), "authenticatorData": _b64(authenticator),
            "signature": _b64(signature)}}


@pytest.fixture
def key():
    return Key()


def check(key, credential, text=TEXT, counters=None):
    approvers = [assertion.Approver("keyring", key.id, key.cose)]
    return assertion.check(credential, text, approvers, counters or {}, RP_ID, ORIGIN)


def test_an_approver_signs_what_they_saw(key):
    approver, counter = check(key, key.assert_(TEXT))
    assert (approver.name, counter) == ("keyring", 7)


@pytest.mark.parametrize("change", [
    {"text": TEXT.replace("ManagementAdministrator", "Administrator")},
    {"flags": UP},
    {"flags": UP | UV | BE},
    {"crossOrigin": True},
    {"topOrigin": "https://elsewhere.example"},
    {"origin": "https://d222222abcdef8.cloudfront.net"},
])
def test_refused(key, change):
    text = change.pop("text", TEXT)
    with pytest.raises(assertion.Refused):
        check(key, key.assert_(TEXT, **change), text=text)


def test_a_replayed_counter_is_refused(key):
    with pytest.raises(assertion.Refused):
        check(key, key.assert_(TEXT, counter=7), counters={key.id: 7})
