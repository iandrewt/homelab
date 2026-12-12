"""OpenPGP's v4 signatures (RFC 4880) over an RSA key, made from a signature over a digest: the release key
signs only digests, and sysupdate checks a channel's sums with gpg."""

import hashlib
import struct
from collections.abc import Callable

# Signs a SHA-256 digest: RSA PKCS#1 v1.5, as KMS's RSASSA_PKCS1_V1_5_SHA_256 does a DIGEST
Signer = Callable[[bytes], bytes]

BINARY, POSITIVE_CERTIFICATION = 0x00, 0x13
RSA, SHA256 = 1, 8


def fingerprint(keyring: bytes) -> bytes:
    """The v4 fingerprint of the keyring's first key."""
    tag, body, _ = _packet(keyring)
    if tag != 6 or body[0] != 4:
        raise ValueError("the keyring doesn't start with a v4 public key")
    return _fingerprint(body)


def suffix(key: bytes, created: int, kind: int = BINARY) -> bytes:
    """What a signature by key hashes after the data: its hashed part and trailer."""
    subpackets = (_subpacket(2, struct.pack(">I", created)) + _subpacket(33, b"\x04" + key)
                  + (_subpacket(27, b"\x03") if kind == POSITIVE_CERTIFICATION else b""))
    hashed = bytes([4, kind, RSA, SHA256]) + struct.pack(">H", len(subpackets)) + subpackets
    return hashed + b"\x04\xff" + struct.pack(">I", len(hashed))


def signature(key: bytes, suffix: bytes, digest: bytes, signed: bytes) -> bytes:
    """The signature packet for a signature over digest, the hash of the data and suffix."""
    hashed = suffix[:-6]
    unhashed = _subpacket(16, key[-8:])
    return _new(2, hashed + struct.pack(">H", len(unhashed)) + unhashed + digest[:2] + _mpi(signed))


def public_key(modulus: int, exponent: int, created: int, uid: str, sign: Signer) -> bytes:
    """A keyring of one RSA key, certified by itself."""
    body = b"\x04" + struct.pack(">I", created) + bytes([RSA]) + _mpi(modulus) + _mpi(exponent)
    key = _fingerprint(body)
    name = uid.encode()
    tail = suffix(key, created, POSITIVE_CERTIFICATION)
    digest = hashlib.sha256(b"\x99" + struct.pack(">H", len(body)) + body
                            + b"\xb4" + struct.pack(">I", len(name)) + name + tail).digest()
    return _new(6, body) + _new(13, name) + signature(key, tail, digest, sign(digest))


def _fingerprint(body: bytes) -> bytes:
    return hashlib.sha1(b"\x99" + struct.pack(">H", len(body)) + body).digest()


def _packet(data: bytes) -> tuple[int, bytes, bytes]:
    """The first packet's tag and body, and what follows it."""
    header = data[0]
    if header & 0x40:
        tag, first = header & 0x3F, data[1]
        if first < 192:
            length, start = first, 2
        elif first < 224:
            length, start = ((first - 192) << 8) + data[2] + 192, 3
        else:
            length, start = struct.unpack(">I", data[2:6])[0], 6
    else:
        tag, size = (header >> 2) & 0x0F, 1 << (header & 0x03)
        length, start = int.from_bytes(data[1:1 + size]), 1 + size
    return tag, data[start:start + length], data[start + length:]


def _new(tag: int, body: bytes) -> bytes:
    return bytes([0xC0 | tag, 0xFF]) + struct.pack(">I", len(body)) + body


def _subpacket(kind: int, body: bytes) -> bytes:
    return bytes([len(body) + 1, kind]) + body


def _mpi(value: bytes | int) -> bytes:
    if isinstance(value, bytes):
        value = int.from_bytes(value)
    return struct.pack(">H", value.bit_length()) + value.to_bytes((value.bit_length() + 7) // 8)
