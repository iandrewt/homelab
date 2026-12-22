import json

import pytest
from homelab.bootstrap.shell import BootstrapError
from homelab.image import publish, signing
from homelab.image.publish import image_channel, merge

IMAGE = "ymir-amd64-vm"


def sums(*versions: str) -> str:
    return "".join(f"{'0' * 64}  {IMAGE}_{v}.efi\n{'1' * 64}  {IMAGE}_{v}.qcow2\n{'3' * 64}  {IMAGE}_{v}.raw.xz\n{'2' * 64}  {IMAGE}_{v}.usr-x86-64.abc.raw\n"
                   for v in versions)


def test_a_channel_keeps_its_newest_versions_by_number_and_prunes_the_rest():
    """sysupdate takes the newest it can see, and a version string sorts 2026.11.10 before 2026.11.9"""
    kept, pruned = merge(sums("2026.11.8", "2026.11.9"), sums("2026.11.10"), image_channel(IMAGE), keep=2)
    assert kept == sums("2026.11.9", "2026.11.10")
    assert pruned == [f"{IMAGE}_2026.11.8.efi", f"{IMAGE}_2026.11.8.qcow2", f"{IMAGE}_2026.11.8.raw.xz", f"{IMAGE}_2026.11.8.usr-x86-64.abc.raw"]


def test_a_channel_holds_releases_alone():
    with pytest.raises(BootstrapError):
        merge("", sums("dev"), image_channel(IMAGE))
    with pytest.raises(BootstrapError):
        merge(f"{'0' * 64}  debian-13-amd64-vm_2026.11.1.efi\n", sums("2026.11.2"), image_channel(IMAGE))


def test_a_promotion_keeps_what_its_release_signed_only_while_stable_is_as_it_was(tmp_path, monkeypatch):
    """Two releases can wait at once: the second's stable, signed before the first was promoted, would drop it"""
    rings = {"canary": sums("2026.11.1", "2026.11.2"), "stable": ""}
    monkeypatch.setenv("IMAGES_BUCKET", "updates")
    monkeypatch.setattr(publish, "_read", lambda uri: rings[uri.split("/")[-2]])
    monkeypatch.setattr(publish, "_signed", lambda out, prefix: rings[prefix.rpartition("/")[2]])
    monkeypatch.setattr(signing, "request", lambda out, number, digests, body: (out / signing.WORK / "SHA256SUMS").write_bytes(body))
    (tmp_path / signing.KEYS).mkdir()
    publish.stage_ahead(image_channel(IMAGE), tmp_path, sums("2026.11.2"))
    ahead = tmp_path / publish.AHEAD
    answer = ahead / signing.WORK / publish.ANSWER
    answer.write_text(json.dumps({}))

    publish.promote(image_channel(IMAGE), "2026.11.2", ahead)
    assert answer.exists()

    rings["stable"] = sums("2026.11.1")
    publish.promote(image_channel(IMAGE), "2026.11.2", ahead)
    assert not answer.exists()
    assert (ahead / signing.WORK / "SHA256SUMS").read_text() == sums("2026.11.1", "2026.11.2")
