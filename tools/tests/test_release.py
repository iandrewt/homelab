import json
from pathlib import Path

import pytest
from homelab.bootstrap.shell import BootstrapError
from homelab.image import release
from homelab.image.release import Tag, outdated, plan, version_of

IMAGES = '''
[debian-13-amd64-vm]
profiles = ["debian-13", "vm"]
architecture = "x86-64"
[ymir-amd64-vm]
profiles = ["ymir", "vm"]
architecture = "x86-64"
[ymir-arm64-raspi3]
profiles = ["ymir", "raspi3"]
architecture = "arm64"
'''
EXTENSIONS = '''
[frr]
images = ["ymir-amd64-vm", "ymir-arm64-raspi3"]
[pdns]
images = ["ymir-amd64-vm"]
'''


@pytest.fixture
def images(tmp_path) -> Path:
    (tmp_path / "images.toml").write_text(IMAGES)
    (tmp_path / "extensions.toml").write_text(EXTENSIONS)
    (tmp_path / "extensions.lock").write_text('[frr]\nversion = "10.7.1-6"\n[pdns]\nversion = "5.1.8-1"\n')
    for profile, verity in {"debian-13": "", "ymir": "\nVerity=defer", "vm": "", "raspi3": ""}.items():
        (tmp_path / "mkosi.profiles" / profile).mkdir(parents=True)
        (tmp_path / "mkosi.profiles" / profile / "mkosi.conf").write_text(f"[Validation]{verity}\n")
    return tmp_path


def test_a_release_is_its_familys_images_or_the_extensions_none_has_published(images):
    ymir = plan(images, Tag.parse("image/ymir/2026.12.4"), None)
    assert (ymir["subjects"], ymir["signs"]) == (["ymir-amd64-vm", "ymir-arm64-raspi3"], ["contents", "uki"])
    assert plan(images, Tag.parse("image/debian-13/2026.12.4"), None)["signs"] == []

    done = {"frr_10.7.1-6.ymir-amd64-vm.raw", "frr_10.7.1-6.ymir-arm64-raspi3.raw", "pdns_5.1.7-2.ymir-amd64-vm.raw"}
    moved = plan(images, Tag.parse("extension/ymir/2026.12.4"), lambda: done)
    assert (moved["subjects"], moved["signs"], moved["contents"]) == (["ymir-amd64-vm.pdns"], ["contents"], "pdns 5.1.8-1")
    with pytest.raises(BootstrapError):
        plan(images, Tag.parse("extension/ymir/2026.12.4"), lambda: done | {"pdns_5.1.8-1.ymir-amd64-vm.raw"})


def test_a_channel_keeps_its_newest_versions_by_number_and_holds_releases_alone():
    """A version string sorts 2026.11.10 before 2026.11.9"""
    names = [f"ymir-amd64-vm_2026.11.{n}.{s}" for n in (8, 9, 10) for s in ("efi", "usr-x86-64.abc.raw.zst")]
    assert outdated([*names, "SHA256SUMS", "SHA256SUMS.gpg"], keep=2) == names[:2]
    with pytest.raises(BootstrapError):
        version_of("ymir-amd64-vm_dev.efi")


def test_publishing_copies_a_release_unless_its_channel_holds_a_newer_one(tmp_path, monkeypatch):
    """Two releases can wait for promotion at once, and be approved in either order"""
    bucket = {}

    def aws(*command, capture=False):
        match command[:3]:
            case ("aws", "s3", "cp"):
                bucket[command[-1]] = Path(command[-2]).read_text()
            case ("aws", "s3api", _):
                prefix = f"s3://updates/{command[command.index('--prefix') + 1]}"
                return json.dumps([k.removeprefix("s3://updates/") for k in bucket if k.startswith(prefix)])

    monkeypatch.setenv("IMAGES_BUCKET", "updates")
    monkeypatch.setattr(release, "run", aws)
    monkeypatch.setattr(release, "_read", lambda uri: bucket.get(uri, ""))
    monkeypatch.setattr(release, "verified", lambda d: [line.split()[1] for line in (d / "SHA256SUMS").read_text().splitlines()])

    def publish(tag, *names):
        directory = tmp_path / tag.replace("/", "-")
        directory.mkdir()
        for name in (*names, "SHA256SUMS.gpg"):
            (directory / name).write_text(tag)
        (directory / "SHA256SUMS").write_text("".join(f"{'0' * 64}  {n}\n" for n in names))
        release._publish(type("Args", (), {"tag": tag, "ring": "stable", "directory": directory}))

    frr, pdns = "s3://updates/ymir/extensions/frr/stable", "s3://updates/ymir/extensions/pdns/stable"
    publish("extension/ymir/2026.12.2", "frr_10.7.1-7.ymir-amd64-vm.raw")
    publish("extension/ymir/2026.12.1", "frr_10.7.1-6.ymir-amd64-vm.raw", "pdns_5.1.8-1.ymir-amd64-vm.raw")
    assert bucket[f"{frr}/SHA256SUMS.gpg"] == "extension/ymir/2026.12.2"
    assert bucket[f"{pdns}/SHA256SUMS.gpg"] == "extension/ymir/2026.12.1"
    assert f"{pdns}/pdns_5.1.8-1.ymir-amd64-vm.raw" in bucket and f"{pdns}/frr_10.7.1-6.ymir-amd64-vm.raw" not in bucket
