"""What sysupdate reads, and a cell imports new machines from: an image's versions in a channel of the update
bucket, and their sums, signed by the release key. A release publishes its build to canary, and promoting copies
a version from canary to stable; each channel keeps its newest versions.

Each is two steps around a signature: `--stage` checks what the channel's sums hold now against the release key's
keyring and asks for the sums with the release's added to be signed (`signing.py`); then, with the answer, the
signature's checked, the channel's sums must be as they were staged, and the files go up before the sums.
A release stages stable with canary, so promoting it is already signed for, unless stable has moved since."""

import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path

from ..bootstrap.shell import BootstrapError, run, say
from ..repo import Repo
from . import builder, images as catalog, signing
from .images import Image

KEEP = 5

# Platform's role, which writes the bucket; the release key signs elsewhere, in a job of its own
PROFILE = "images-publish"
STAGED = "channel.json"
ANSWER = "signatures-sums.json"
# Under a build's directory, stable as it'll be once the release is promoted
AHEAD = "stable"
# Where a GitHub release's sums are signed, as a request's subject: no image's name
RELEASE = builder.CACHE / "release"


def register(verbs) -> None:
    publish = verbs.add_parser(
        "publish", help="publish an image-based release to its canary channel",
        description="Adds the release assembled in the cache to the image's canary channel of the update bucket, "
        f"keeping its newest {KEEP} versions. The bucket is IMAGES_BUCKET, written as AWS profile {PROFILE}.",
    )
    publish.add_argument("image", help="an image-based image in images/images.toml, e.g. ymir-amd64-vm")
    add_stage(publish, f"asks for stable's too, in {AHEAD}/{signing.WORK}/, to promote it with")
    publish.set_defaults(run=_publish)

    promote = verbs.add_parser(
        "promote", help="promote a version of an image-based image from canary to stable",
        description=f"Copies a version from the image's canary channel to stable, keeping its newest {KEEP} "
        "versions.",
    )
    promote.add_argument("image", help="an image-based image in images/images.toml, e.g. ymir-amd64-vm")
    promote.add_argument("version", help="a version canary has, e.g. 2026.11.2")
    add_stage(promote, "asks for nothing where the answer its release was given still holds")
    promote.set_defaults(run=_promote)

    sums = verbs.add_parser(
        "release-sums", help="sign a GitHub release's sums with the release key",
        description="Asks for a GitHub release's SHA256SUMS to be signed, as a channel's are, in "
        f"{RELEASE}/{signing.WORK}/request-sums.json; then, with the answer, writes SHA256SUMS.gpg beside them, "
        "checked against images/secure-boot/updates.pgp.",
    )
    sums.add_argument("directory", type=Path, help="the release's files and their SHA256SUMS")
    sums.add_argument("--stage", action="store_true", help="ask for the signature, rather than join it")
    sums.set_defaults(run=_release_sums)


def add_stage(parser, also: str) -> None:
    parser.add_argument("--stage", action="store_true",
                        help="check the channel and ask for its new sums to be signed, in "
                        f"{builder.CACHE}/<image>/signing/request-sums.json; without it, publish with the answer, "
                        f"{ANSWER}. It {also}")


@dataclass(frozen=True)
class Channel:
    """What a release adds its files to, under a prefix of the bucket, and how their names hold its version."""
    prefix: str
    # A file's name, its version the first group
    name: str
    # What a release's version looks like
    version: str

    def version_of(self, name: str) -> str:
        if not (match := re.fullmatch(self.name, name)):
            raise BootstrapError(f"{name} isn't a file of {self.prefix}'s")
        if not re.fullmatch(self.version, match[1]):
            raise BootstrapError(f"{self.prefix} holds releases, versioned as {self.version}, not {match[1]}")
        return match[1]


def image_channel(image: str) -> Channel:
    return Channel(image, rf"{re.escape(image)}_(.+?)\.(?:efi|systemd-boot|usr-.*|qcow2|raw\.xz)", r"\d+(\.\d+)*")


def merge(old: str, new: str, channel: Channel, keep: int = KEEP) -> tuple[str, list[str]]:
    """A channel's sums with new's added, its newest `keep` versions kept, and the files it no longer holds."""
    lines = {}
    for line in (old + new).splitlines():
        if line.strip():
            lines[line.split(maxsplit=1)[1].lstrip("*")] = line
    versions: dict[str, list[str]] = {}
    for name in lines:
        versions.setdefault(channel.version_of(name), []).append(name)
    newest = sorted(versions, key=_order, reverse=True)
    sums = "".join(f"{lines[name]}\n" for version in sorted(newest[:keep], key=_order) for name in sorted(versions[version]))
    return sums, sorted(name for version in newest[keep:] for name in versions[version])


def _order(version: str) -> tuple[int, ...]:
    return tuple(int(part) for part in re.split(r"[.-]", version))


def _publish(args) -> int:
    images = builder.ensure()
    image = _image_based(images, args.image)
    out = builder.CACHE / image.name
    if not args.stage:
        finish(out)
        return 0
    sums = (out / "updates" / "SHA256SUMS").read_text()
    files = {name: f"updates/{name}" for name in names(sums)}
    # What a new machine starts from, kept as long as its version is: a cell's import, or a card's, compressed
    suffix = image.format
    if image.format == "raw":
        run("xz", "--threads=0", "--keep", "--force", str(out / f"{image.name}.raw"))
        suffix = "raw.xz"
    disk = f"{image.name}_{image_channel(image.name).version_of(next(iter(files)))}.{suffix}"
    files[disk] = f"{image.name}.{suffix}"
    with (out / files[disk]).open("rb") as stream:
        sums += f"{hashlib.file_digest(stream, 'sha256').hexdigest()}  {disk}\n"
    signing.keys(images, out, "release")
    stage(image_channel(image.name), out, "canary", sums, files)
    stage_ahead(image_channel(image.name), out, sums)
    return 0


def _promote(args) -> int:
    images = builder.ensure()
    image = _image_based(images, args.image)
    out = builder.CACHE / image.name
    if args.stage:
        signing.keys(images, out, "release")
        promote(image_channel(image.name), args.version, out)
    else:
        finish(out)
    return 0


def _release_sums(args) -> int:
    # The keyring alone, copied here: what this runs in has no builder
    keyring = RELEASE / signing.KEYS / signing.KEYRING
    keyring.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy(Repo.discover().root / "images" / "secure-boot" / "updates.pgp", keyring)
    sums = (args.directory / "SHA256SUMS").read_bytes()
    if args.stage:
        (RELEASE / signing.WORK).mkdir(exist_ok=True)
        signing.request(RELEASE, "sums", {}, sums)
        say(f"asked for {args.directory / 'SHA256SUMS'} to be signed: {RELEASE / signing.WORK / 'request-sums.json'}")
        return 0
    if (RELEASE / signing.WORK / "SHA256SUMS").read_bytes() != sums:
        raise BootstrapError(f"{args.directory / 'SHA256SUMS'} isn't what was staged to be signed")
    (args.directory / "SHA256SUMS.gpg").write_bytes(signing.sums_signature(RELEASE, "sums"))
    _verify(RELEASE, args.directory / "SHA256SUMS", args.directory / "SHA256SUMS.gpg")
    say(f"signed {args.directory / 'SHA256SUMS'}")
    return 0


def stage(channel: Channel, out: Path, ring: str, sums: str, sources: dict[str, str]) -> None:
    """Asks for one of a channel's rings to be signed with sums' files added, from sources in the bucket or under
    out, once what it holds checks out against the release key."""
    prefix = f"s3://{_bucket()}/{channel.prefix}/{ring}"
    old = _signed(out, prefix)
    merged, pruned = merge(old, sums, channel)
    (out / signing.WORK).mkdir(exist_ok=True)
    signing.request(out, "sums", {}, merged.encode())
    (out / signing.WORK / STAGED).write_text(json.dumps(
        {"prefix": prefix, "old": old, "sources": sources, "pruned": pruned}, indent=2) + "\n")
    say(f"staged {', '.join(sorted({channel.version_of(n) for n in sources}))} for {prefix}: "
        f"{out / signing.WORK / 'request-sums.json'}")


def stage_ahead(channel: Channel, out: Path, sums: str) -> None:
    """Stages stable with what's going to canary, so one signing covers both."""
    shutil.copytree(out / signing.KEYS, out / AHEAD / signing.KEYS, dirs_exist_ok=True)
    stage(channel, out / AHEAD, "stable", sums, _from_canary(channel, sums))


def _from_canary(channel: Channel, sums: str) -> dict[str, str]:
    return {name: f"s3://{_bucket()}/{channel.prefix}/canary/{name}" for name in names(sums)}


def promote(channel: Channel, version: str, out: Path) -> None:
    """Stages a version canary holds for stable, unless its release did and stable hasn't moved since."""
    sums = "".join(f"{line}\n" for line in _signed(out, f"s3://{_bucket()}/{channel.prefix}/canary").splitlines()
                   if line.strip() and channel.version_of(line.split(maxsplit=1)[1]) == version)
    if not sums:
        raise BootstrapError(f"{channel.prefix}'s canary has no {version}")
    if _holds(channel, out, sums):
        say(f"{channel.prefix}'s stable was signed with {version}'s release")
        return
    (out / signing.WORK / ANSWER).unlink(missing_ok=True)
    stage(channel, out, "stable", sums, _from_canary(channel, sums))


def _holds(channel: Channel, out: Path, sums: str) -> bool:
    work = out / signing.WORK
    if not (work / ANSWER).is_file():
        return False
    staged, merged = json.loads((work / STAGED).read_text()), (work / "SHA256SUMS").read_text()
    prefix = f"s3://{_bucket()}/{channel.prefix}/stable"
    # Already written, it's a re-run's, which finishes what the one before began
    return (staged["prefix"] == prefix and staged["sources"] == _from_canary(channel, sums)
            and set(sums.splitlines()) <= set(merged.splitlines())
            and _read(f"{prefix}/SHA256SUMS") in (staged["old"], merged))


def finish(out: Path) -> None:
    """What was staged, with its sums' signature, once it checks out and the channel's unchanged. The files go
    first and the sums last, so a client never reads sums whose files aren't there."""
    staged = json.loads((out / signing.WORK / STAGED).read_text())
    prefix = staged["prefix"]
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        (work / "SHA256SUMS").write_bytes((out / signing.WORK / "SHA256SUMS").read_bytes())
        (work / "SHA256SUMS.gpg").write_bytes(signing.sums_signature(out, "sums"))
        _verify(out, work / "SHA256SUMS", work / "SHA256SUMS.gpg")
        # Or as they'd be written, from a run that failed after
        if _read(f"{prefix}/SHA256SUMS") not in (staged["old"], (work / "SHA256SUMS").read_text()):
            raise BootstrapError(f"{prefix}'s sums changed since they were staged: stage it again")
        say(f"publishing to {prefix}")
        for name, source in staged["sources"].items():
            # Not the source's tags, the CLI's default for a copy within the bucket, which the publish role may not read
            props = ["--copy-props", "metadata-directive"] if source.startswith("s3://") else []
            path = source if source.startswith("s3://") else str(out / source)
            run("aws", "s3", "cp", "--profile", PROFILE, "--only-show-errors", *props, path, f"{prefix}/{name}")
        for name in ("SHA256SUMS.gpg", "SHA256SUMS"):
            run("aws", "s3", "cp", "--profile", PROFILE, "--only-show-errors", str(work / name), f"{prefix}/{name}")
    for name in staged["pruned"]:
        run("aws", "s3", "rm", "--profile", PROFILE, "--only-show-errors", f"{prefix}/{name}")
    if staged["pruned"]:
        say(f"pruned {len(staged['pruned'])} files from {prefix}")


def _signed(out: Path, prefix: str) -> str:
    """A ring's sums, checked against the release key, or nothing if it has none yet."""
    sums = _read(f"{prefix}/SHA256SUMS")
    if not sums:
        return ""
    if not (signature := _read(f"{prefix}/SHA256SUMS.gpg", binary=True)):
        raise BootstrapError(f"{prefix}/SHA256SUMS.gpg is missing, so the channel's sums can't be checked")
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "SHA256SUMS").write_text(sums)
        (Path(tmp) / "SHA256SUMS.gpg").write_bytes(signature)
        _verify(out, Path(tmp) / "SHA256SUMS", Path(tmp) / "SHA256SUMS.gpg")
    return sums


def _verify(out: Path, sums: Path, signature: Path) -> None:
    keyring = out / signing.KEYS / signing.KEYRING
    result = subprocess.run(["gpgv", "--keyring", str(keyring.resolve()), str(signature), str(sums)],
                            capture_output=True, text=True, check=False)
    if result.returncode:
        raise BootstrapError(f"{sums.name} isn't signed by {keyring.name}'s key: {result.stderr.strip()}")


def _read(uri: str, binary: bool = False) -> str | bytes:
    """An object's content, or empty if there's none: the publish role may list, so a missing one is a 404."""
    result = subprocess.run(["aws", "s3", "cp", "--profile", PROFILE, "--only-show-errors", uri, "-"],
                            capture_output=True, check=False)
    if result.returncode == 0:
        return result.stdout if binary else result.stdout.decode()
    if b"404" in result.stderr or b"Not Found" in result.stderr:
        return b"" if binary else ""
    raise BootstrapError(f"reading {uri} failed: {result.stderr.decode().strip()}")


def names(sums: str) -> list[str]:
    return [line.split(maxsplit=1)[1].lstrip("*") for line in sums.splitlines() if line.strip()]


def _image_based(images: Path, name: str) -> Image:
    image = catalog.load(images, name)
    if not image.image_based:
        raise BootstrapError(f"{name} isn't image-based: nothing updates it in place")
    return image


def _bucket() -> str:
    if not (bucket := os.environ.get("IMAGES_BUCKET")):
        raise BootstrapError("IMAGES_BUCKET names the update bucket: platform/aws/images's output `bucket`")
    return bucket
