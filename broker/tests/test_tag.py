import os
import shutil
import subprocess

import pytest
from broker import tag

pytestmark = pytest.mark.skipif(not (shutil.which("gpg") and shutil.which("gpgv") and shutil.which("git")),
                                reason="needs gpg, gpgv and git")


@pytest.fixture(scope="module")
def signed(tmp_path_factory):
    """A tag git signed, as `git cat-file tag` gives it, and a keyring of the key that signed it."""
    home = tmp_path_factory.mktemp("gnupg")
    repo = tmp_path_factory.mktemp("repo")
    env = {**os.environ, "GNUPGHOME": str(home), "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"}
    run = lambda *args, **kw: subprocess.run(args, env=env, check=True, capture_output=True, **kw)  # noqa: E731
    run("gpg", "--batch", "--passphrase", "", "--quick-gen-key", "Test <test@example.invalid>", "ed25519", "sign", "1d")
    fingerprint = run("gpg", "--list-keys", "--with-colons", text=True).stdout.split("fpr:::::::::")[1].split(":")[0]
    run("git", "-C", repo, "init", "-q")
    for key, value in (("user.name", "Test"), ("user.email", "test@example.invalid"), ("user.signingkey", fingerprint)):
        run("git", "-C", repo, "config", key, value)
    run("git", "-C", repo, "commit", "-q", "--allow-empty", "-m", "release")
    run("git", "-C", repo, "tag", "-s", "-m", "ymir-amd64-vm 2026.12.1", "image/ymir-amd64-vm/2026.12.1")
    commit = run("git", "-C", repo, "rev-parse", "HEAD", text=True).stdout.strip()
    raw = run("git", "-C", repo, "cat-file", "tag", "image/ymir-amd64-vm/2026.12.1").stdout
    keyring = home / "yours.pgp"
    keyring.write_bytes(run("gpg", "--export", fingerprint).stdout)
    return raw, commit, keyring, fingerprint


def test_your_tag_names_its_commit(signed):
    raw, commit, keyring, fingerprint = signed
    assert tag.check(raw, "refs/tags/image/ymir-amd64-vm/2026.12.1", commit, keyring) == fingerprint


@pytest.mark.parametrize("ref, commit, edit", [
    ("refs/tags/image/ymir-amd64-vm/2026.12.2", None, None),
    (None, "0" * 40, None),
    (None, None, (b"ymir-amd64-vm 2026.12.1", b"ymir-amd64-vm 2026.12.2")),
])
def test_refused(signed, ref, commit, edit):
    raw, real, keyring, _ = signed
    if edit:
        raw = raw.replace(*edit)
    with pytest.raises(tag.Refused):
        tag.check(raw, ref or "refs/tags/image/ymir-amd64-vm/2026.12.1", commit or real, keyring)
