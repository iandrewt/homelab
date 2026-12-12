import hashlib
import shutil
import subprocess

import pytest

from homelab.image import openpgp

pytestmark = pytest.mark.skipif(not (shutil.which("openssl") and shutil.which("gpgv")), reason="needs openssl and gpgv")


def test_gpgv_accepts_a_signature_made_from_a_digest(tmp_path):
    key = tmp_path / "key.pem"
    subprocess.run(["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", key],
                   check=True, capture_output=True)
    modulus = subprocess.run(["openssl", "rsa", "-in", key, "-noout", "-modulus"], check=True, capture_output=True,
                             text=True).stdout.strip().removeprefix("Modulus=")

    def sign(digest: bytes) -> bytes:
        return subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", key, "-pkeyopt", "digest:sha256"],
                              input=digest, check=True, capture_output=True).stdout

    keyring = openpgp.public_key(int(modulus, 16), 65537, 1793491200, "test", sign)
    sums = b"0" * 64 + b"  ymir_1.efi\n"
    fingerprint = openpgp.fingerprint(keyring)
    suffix = openpgp.suffix(fingerprint, 1793491300)
    digest = hashlib.sha256(sums + suffix).digest()
    (tmp_path / "keyring.pgp").write_bytes(keyring)
    (tmp_path / "SHA256SUMS").write_bytes(sums)
    (tmp_path / "SHA256SUMS.gpg").write_bytes(openpgp.signature(fingerprint, suffix, digest, sign(digest)))

    checked = subprocess.run(["gpgv", "--status-fd", "1", "--keyring", tmp_path / "keyring.pgp",
                              tmp_path / "SHA256SUMS.gpg", tmp_path / "SHA256SUMS"], capture_output=True, text=True)
    assert f"VALIDSIG {fingerprint.hex().upper()} " in checked.stdout, checked.stderr
