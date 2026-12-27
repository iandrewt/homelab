"""A release's signatures, made offline: a build signs nothing, but asks for SHA-256 digests to be signed, which
the release key signs in a job that does nothing else (`images.yml`'s), or a test build's own key here.

A request is `request-<what>.json` in the build's `signing/`: `digests`, each a name and its hex. Its answer is
`signatures-<what>.json`, each name's RSA PKCS#1 v1.5 signature over its digest, in base64, as KMS's
RSASSA_PKCS1_V1_5_SHA_256 makes of a DIGEST. A release's sums are asked for apart, by `suffix`, the hex of what OpenPGP
hashes after them, so whatever signs them reads the sums it signs: over SHA-256 of the two, as `sums`."""

import base64
import hashlib
import json
import os
import shutil
import time
from pathlib import Path

from . import builder, openpgp

KEYS = "keys"
WORK = "signing"
# Where a keyring makes sysupdate check sums with it, and so where an image carries its own
KEYRING = "tree/usr/lib/systemd/import-pubring.pgp"
# What the builder writes as, so what it leaves is ours
USER = f"{os.getuid()}:{os.getgid()}"

# A build's own, made where it has none, as the release's are laid out: what verity, PCR policies and Secure
# Boot are signed by, what each image enrolls, signed by itself as PK, KEK and db, and its OpenPGP keyring
TEST_KEYS = """
set -eu
mkdir -p /out/keys/auto
cd /out/keys
openssl req -quiet -new -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \\
  -subj "/CN=homelab image test/" -keyout db.key -out db.crt 2>/dev/null
cert-to-efi-sig-list -g "$(uuidgen)" db.crt db.esl
for name in PK KEK db; do sign-efi-sig-list -k db.key -c db.crt $name db.esl auto/$name.auth >/dev/null; done
openssl x509 -in db.crt -noout -modulus | cut -d= -f2
"""

SIGN = """
set -eu
cd /out/signing/digests
for digest in *.bin; do
  openssl pkeyutl -sign -inkey /out/keys/db.key -pkeyopt digest:sha256 -in "$digest" -out "${digest%.bin}.sig"
done
"""


def keys(images: Path, out: Path, sign: str) -> None:
    """The keys a build lays out and its test enrolls, in out: its own, or the release key's certificate and
    what it's enrolled by."""
    if sign == "test" and all((out / KEYS / p).exists() for p in ("db.key", "auto/db.auth", KEYRING)):
        return
    builder.run_in({out: "/out"}, "rm", "-rf", f"/out/{KEYS}")
    if sign == "test":
        modulus = builder.run_in({out: "/out"}, "sh", "-c", TEST_KEYS, user=USER, capture=True).strip()
        (out / WORK).mkdir(exist_ok=True)
        keyring = openpgp.public_key(int(modulus, 16), 65537, 1793491200, "homelab image test updates",
                                     lambda digest: _sign_locally(out, {"key": digest})["key"])
        (out / KEYS / KEYRING).parent.mkdir(parents=True)
        (out / KEYS / KEYRING).write_bytes(keyring)
        return
    (out / KEYS / KEYRING).parent.mkdir(parents=True)
    release = images / "secure-boot"
    shutil.copy(release / "db.crt", out / KEYS / "db.crt")
    shutil.copytree(release / "auto", out / KEYS / "auto")
    shutil.copy(release / "updates.pgp", out / KEYS / KEYRING)


def request(out: Path, what: str, digests: dict[str, bytes]) -> None:
    """Asks for digests to be signed."""
    (out / WORK / f"request-{what}.json").write_text(
        json.dumps({"digests": {name: digest.hex() for name, digest in digests.items()}}, indent=2) + "\n")


def signatures(out: Path, what: str) -> dict[str, bytes]:
    """A request's signatures, each checked against the request's names."""
    wanted = set(json.loads((out / WORK / f"request-{what}.json").read_text())["digests"])
    signed = {name: base64.b64decode(value, validate=True)
              for name, value in json.loads((out / WORK / f"signatures-{what}.json").read_text()).items()}
    if set(signed) != wanted:
        raise ValueError(f"{what} asked for {sorted(wanted)}, and was answered for {sorted(signed)}")
    return signed


def sign_locally(out: Path, what: str) -> None:
    """Answers a request with the build's own key."""
    body = json.loads((out / WORK / f"request-{what}.json").read_text())
    signed = _sign_locally(out, {name: bytes.fromhex(value) for name, value in body["digests"].items()})
    (out / WORK / f"signatures-{what}.json").write_text(
        json.dumps({name: base64.b64encode(value).decode() for name, value in signed.items()}) + "\n")


def ask_sums(keyring: bytes) -> dict:
    """A request for sums to be signed as a keyring's key, now."""
    return {"digests": {}, "suffix": openpgp.suffix(openpgp.fingerprint(keyring), int(time.time())).hex()}


def join_sums(keyring: bytes, asked: dict, sums: bytes, signature: str) -> bytes:
    """The sums' OpenPGP signature, from the answer in base64."""
    suffix = bytes.fromhex(asked["suffix"])
    return openpgp.signature(openpgp.fingerprint(keyring), suffix, hashlib.sha256(sums + suffix).digest(),
                             base64.b64decode(signature, validate=True))


def sign_sums(out: Path, directory: Path) -> None:
    """A directory's sums, signed by the build's own key."""
    keyring, sums = (out / KEYS / KEYRING).read_bytes(), (directory / "SHA256SUMS").read_bytes()
    asked = ask_sums(keyring)
    signed = _sign_locally(out, {"sums": hashlib.sha256(sums + bytes.fromhex(asked["suffix"])).digest()})
    (directory / "SHA256SUMS.gpg").write_bytes(
        join_sums(keyring, asked, sums, base64.b64encode(signed["sums"]).decode()))


def _sign_locally(out: Path, digests: dict[str, bytes]) -> dict[str, bytes]:
    directory = out / WORK / "digests"
    shutil.rmtree(directory, ignore_errors=True)
    directory.mkdir(parents=True)
    for name, digest in digests.items():
        (directory / f"{name}.bin").write_bytes(digest)
    builder.run_in({out: "/out"}, "sh", "-c", SIGN, user=USER)
    signed = {name: (directory / f"{name}.sig").read_bytes() for name in digests}
    shutil.rmtree(directory)
    return signed
