"""A family's release, as images.yml makes one from its tag: `image/<family>/<version>` is each image of the family,
and `extension/<family>/<version>` each extension over it whose locked version no release has published yet.

Each is built apart, as a subject, `<image>` or `<image>.<extension>`, and signed (`assemble.py`). What they
finish goes together in one directory with its SHA256SUMS, which the release key signs last. That directory is the
release: on GitHub, and in the channels sysupdate reads, so publishing to one is copying it there, and promoting is
publishing to the next. A channel's sums are its newest release's alone, since sysupdate takes the newest version it
sees; the files of the last few stay, for a cell's import that names one."""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tomllib
import urllib.request
from dataclasses import dataclass
from pathlib import Path

from ..bootstrap.shell import BootstrapError, run, say
from ..repo import Repo
from . import assemble, build, builder, extension as extensions, images as catalog, signing, test
from .images import Image

KEEP = 5
# What a job uploads: each subject's request, by its name, and the files it finished
REQUESTS = builder.CACHE / "requests"
FINISHED = builder.CACHE / "release"
SUMS = "SHA256SUMS"
# The sums' own request, which no image is named
SUBJECT = "release"
RINGS = ("canary", "stable")
# <image>_<version>.<what it is>, or <extension>_<version>.<image>.<what it is>
FILE = re.compile(r"([a-z0-9-]+)_(\d+(?:\.\d+)*(?:-\d+)?)\.[a-z].*")


def register(verbs) -> None:
    release = verbs.add_parser("release", help="make a family's release, as images.yml does", description=__doc__)
    steps = release.add_subparsers(dest="step", required=True)

    def step(name: str, does, help: str, *arguments: tuple[str, str]) -> None:
        parser = steps.add_parser(name, help=help, description=help)
        for argument, what in arguments:
            parser.add_argument(argument, help=what, **({"type": Path} if argument == "directory" else {}))
        parser.set_defaults(run=does)

    tag = ("tag", "e.g. image/ymir/2026.12.4")
    subject = ("subject", "e.g. ymir-amd64-vm, or ymir-amd64-vm.frr")
    directory = ("directory", "the release's files")
    step("plan", _plan, "print what a tag releases, as a job's outputs", tag)
    step("build", _build, f"build a subject, and ask for its signatures in {REQUESTS}", tag, subject)
    step("join", _join, "join a subject's signatures, a sign job's output on stdin, and leave its finished files in "
         f"{FINISHED}, or ask for its UKI's", subject)
    step("test", _test, "boot a finished subject, an extension on its family's newest release", tag, subject)
    step("collect", _collect, f"write a release's {SUMS}, and ask for its signature in {REQUESTS}", directory)
    step("sign", _sign, f"write {SUMS}.gpg from a sign job's output on stdin", directory)
    publish = steps.add_parser("publish", help="copy a release to a channel, unless it holds a newer one",
                               description="Checks the release against the release key, and copies it to the bucket "
                               f"IMAGES_BUCKET names, keeping the files of a channel's newest {KEEP} versions.")
    publish.add_argument("tag", help=tag[1])
    publish.add_argument("ring", choices=RINGS)
    publish.add_argument("directory", type=Path, help=directory[1])
    publish.set_defaults(run=_publish)


@dataclass(frozen=True)
class Tag:
    kind: str
    family: str
    version: str

    @classmethod
    def parse(cls, name: str) -> "Tag":
        if not (match := re.fullmatch(r"(image|extension)/([a-z0-9-]+)/(\d+(?:\.\d+)*)", name)):
            raise BootstrapError(f"{name} isn't a release's tag: image/<family>/<version>, or extension/")
        return cls(*match.groups())


def _plan(args) -> int:
    for key, value in plan(Repo.discover().root / "images", Tag.parse(args.tag), _published).items():
        print(f"{key}={value if isinstance(value, str) else json.dumps(value)}")
    return 0


def plan(images: Path, tag: Tag, published) -> dict:
    entries = tomllib.loads((images / "images.toml").read_text())
    # An image's family is its first profile
    members = {name: e for name, e in entries.items() if e["profiles"][0] == tag.family}
    if not members:
        raise BootstrapError(f"{tag.family} is no family in images/images.toml: an image's first profile is its family")
    if tag.kind == "extension":
        lock, done = extensions.read_lock(images), published()
        contents = {f"{image}.{name}": f"{name} {lock[name]['version']}"
                    for name, e in catalog.extensions(images).items() for image in e["images"]
                    if image in members and f"{name}_{lock[name]['version']}.{image}.raw" not in done}
        if not contents:
            raise BootstrapError(f"every extension over {tag.family} is released at the version its lock holds")
        signs = [assemble.CONTENTS]
    else:
        contents = {image: image for image in members}
        # A mutable image isn't signed, but its release's sums are
        signs = [assemble.CONTENTS, assemble.UKI] if any(_image_based(images, e["profiles"]) for e in members.values()) else []
    return {
        "kind": tag.kind,
        "signs": signs,
        "subjects": list(contents),
        "builds": [{"subject": s, "image": (image := s.partition(".")[0]), "architecture": members[image]["architecture"]}
                   for s in contents],
        "title": f"{tag.family}{' extensions' if tag.kind == 'extension' else ''} {tag.version}",
        "contents": ", ".join(dict.fromkeys(contents.values())),
    }


def _image_based(images: Path, profiles: list[str]) -> bool:
    return any("\nVerity=defer" in (images / "mkosi.profiles" / p / "mkosi.conf").read_text() for p in profiles)


def _published() -> set[str]:
    """Every file an extension release has on GitHub: a version is released once."""
    names = set()
    for page in range(1, 100):
        request = urllib.request.Request(
            f"{os.environ['GITHUB_API_URL']}/repos/{os.environ['GITHUB_REPOSITORY']}/releases?per_page=100&page={page}",
            headers={"Authorization": f"Bearer {os.environ['GH_TOKEN']}", "Accept": "application/vnd.github+json"})
        with urllib.request.urlopen(request, timeout=30) as response:
            if not (batch := json.load(response)):
                break
        names |= {a["name"] for r in batch if r["tag_name"].startswith("extension/") for a in r["assets"]}
    return names


def _subject(images: Path, subject: str) -> tuple[Image, extensions.Extension | None, Path]:
    name, _, extension = subject.partition(".")
    return catalog.load(images, name), extensions.load(images, extension) if extension else None, builder.CACHE / name


def _build(args) -> int:
    images = builder.ensure()
    image, extension, out = _subject(images, args.subject)
    if extension:
        extensions.build_locked(images, extension, image, "release")
    else:
        version = Tag.parse(args.tag).version
        build.build(images, image, version, "release")
        if not image.image_based:
            shutil.rmtree(out / signing.WORK, ignore_errors=True)
            (out / signing.WORK).mkdir()
            (out / signing.WORK / "state.json").write_text(json.dumps({"version": version, "asks": None}) + "\n")
    _ask(args.subject, out)
    return 0


def _ask(subject: str, out: Path) -> None:
    if what := json.loads((out / signing.WORK / "state.json").read_text())["asks"]:
        REQUESTS.mkdir(parents=True, exist_ok=True)
        shutil.copy(out / signing.WORK / f"request-{what}.json", REQUESTS / f"{subject}.json")


def _join(args) -> int:
    images = builder.ensure()
    image, extension, out = _subject(images, args.subject)
    state = json.loads((out / signing.WORK / "state.json").read_text())
    if what := state["asks"]:
        (out / signing.WORK / f"signatures-{what}.json").write_text(json.dumps(json.load(sys.stdin)[args.subject]))
    if extension:
        files = extensions.join(images, extension, image)
    else:
        files = []
        if image.image_based:
            if not assemble.assemble(images, image, out):
                _ask(args.subject, out)
                return 0
            build.collect(image, out, state["version"])
            files = [p for p in (out / "updates").iterdir() if p.name != SUMS]
        files += [_disk(image, out), out / f"{image.name}.packages"]
    FINISHED.mkdir(parents=True, exist_ok=True)
    for file in files:
        # What only the build names bare: what a new machine starts from, and its packages
        name = re.sub(rf"^{re.escape(image.name)}\.", f"{image.name}_{state.get('version')}.", file.name)
        shutil.copy(file, FINISHED / name)
    return 0


def _disk(image: Image, out: Path) -> Path:
    disk = out / f"{image.name}.{image.format}"
    if image.format == "raw":
        run("xz", "--threads=0", "--keep", "--force", str(disk))
        return disk.with_suffix(".raw.xz")
    return disk


def _test(args) -> int:
    images = builder.ensure()
    image, extension, out = _subject(images, args.subject)
    if not extension:
        return test.test(images, image, out / f"{image.name}.{image.format}", "release")
    _newest(Tag.parse(args.tag).family, image, out)
    return extensions.test(image, [extension.name], [], "release")


def _newest(family: str, image: Image, out: Path) -> None:
    """The family's newest release of the image, where its own build would be."""
    tags = run("gh", "release", "list", "--limit", "100", "--json", "tagName", "--jq", ".[].tagName", capture=True).split()
    tag = max((t for t in tags if t.startswith(f"image/{family}/")), key=lambda t: _order(Tag.parse(t).version))
    say(f"testing on {tag}")
    suffix = "raw.xz" if image.format == "raw" else image.format
    disk = out / f"{image.name}.{suffix}"
    # An older release has `-` before the version
    run("gh", "release", "download", tag, "--pattern", f"{image.name}[-_]*.{suffix}", "--output", str(disk), "--clobber")
    if image.format == "raw":
        run("xz", "--decompress", "--force", str(disk))


def _collect(args) -> int:
    lines = []
    for file in sorted(p for p in args.directory.iterdir() if not p.name.startswith(SUMS)):
        version_of(file.name)
        with file.open("rb") as stream:
            lines.append(f"{hashlib.file_digest(stream, 'sha256').hexdigest()}  {file.name}\n")
    sums = "".join(lines)
    (args.directory / SUMS).write_text(sums)
    REQUESTS.mkdir(parents=True, exist_ok=True)
    (REQUESTS / f"{SUBJECT}.json").write_text(json.dumps(signing.ask_sums(_keyring().read_bytes())) + "\n")
    shutil.copy(args.directory / SUMS, REQUESTS / f"{SUBJECT}.sums")
    print(sums, end="")
    return 0


def _sign(args) -> int:
    request = json.loads((REQUESTS / f"{SUBJECT}.json").read_text())
    (args.directory / f"{SUMS}.gpg").write_bytes(signing.join_sums(
        _keyring().read_bytes(), request, (args.directory / SUMS).read_bytes(), json.load(sys.stdin)[SUBJECT]["sums"]))
    verified(args.directory)
    say(f"signed {args.directory / SUMS}")
    return 0


def _keyring() -> Path:
    return Repo.discover().root / "images" / "secure-boot" / "updates.pgp"


def verified(directory: Path) -> list[str]:
    """The files a release's sums name, once the release key signed them and each is what they say."""
    result = subprocess.run(["gpgv", "--keyring", str(_keyring()), str(directory / f"{SUMS}.gpg"), str(directory / SUMS)],
                            capture_output=True, text=True, check=False)
    if result.returncode:
        raise BootstrapError(f"{directory / SUMS} isn't signed by the release key: {result.stderr.strip()}")
    names = []
    for line in (directory / SUMS).read_text().splitlines():
        digest, name = line.split(maxsplit=1)
        with (directory / name).open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != digest:
                raise BootstrapError(f"{name} isn't the file {SUMS} names")
        names.append(name)
    return names


def version_of(name: str) -> str:
    if not (match := FILE.fullmatch(name)):
        raise BootstrapError(f"{name} isn't a release's file: <name>_<version>.<what it is>")
    return match[2]


def _order(version: str) -> tuple[int, ...]:
    return tuple(int(part) for part in re.split(r"[.-]", version))


def channels(tag: Tag, names: list[str]) -> dict[str, list[str]]:
    """Where machines read each file: an image's in its family's folder, an extension's in one of its own, since a
    machine takes each at its own version."""
    if tag.kind == "image":
        return {tag.family: names}
    found: dict[str, list[str]] = {}
    for name in names:
        found.setdefault(f"{tag.family}/extensions/{name.partition('_')[0]}", []).append(name)
    return found


def _publish(args) -> int:
    tag = Tag.parse(args.tag)
    for prefix, names in channels(tag, verified(args.directory)).items():
        channel = f"s3://{_bucket()}/{prefix}/{args.ring}"
        version = version_of(names[0])
        held = [line.split(maxsplit=1)[1] for line in _read(f"{channel}/{SUMS}").splitlines()]
        if (now := channels(tag, held).get(prefix)) and _order(version_of(now[0])) > _order(version):
            say(f"{channel} already holds {version_of(now[0])}, newer than {version}")
            continue
        say(f"publishing {version} to {channel}")
        # The sums last, so a machine never reads sums whose files aren't there
        for name in (*names, f"{SUMS}.gpg", SUMS):
            run("aws", "s3", "cp", "--only-show-errors", str(args.directory / name), f"{channel}/{name}")
        for name in outdated(_list(channel)):
            run("aws", "s3", "rm", "--only-show-errors", f"{channel}/{name}")
    return 0


def outdated(names: list[str], keep: int = KEEP) -> list[str]:
    """The files of every version but a channel's newest few."""
    versions = {name: version_of(name) for name in names if not name.startswith(SUMS)}
    kept = sorted(set(versions.values()), key=_order)[-keep:]
    return [name for name, version in versions.items() if version not in kept]


def _list(channel: str) -> list[str]:
    bucket, _, prefix = channel.removeprefix("s3://").partition("/")
    listed = json.loads(run("aws", "s3api", "list-objects-v2", "--bucket", bucket, "--prefix", f"{prefix}/",
                            "--query", "Contents[].Key", "--output", "json", capture=True))
    return [key.removeprefix(f"{prefix}/") for key in listed or []]


def _read(uri: str) -> str:
    """An object's text, or empty if there's none: the publish role may list, so a missing one is a 404."""
    result = subprocess.run(["aws", "s3", "cp", "--only-show-errors", uri, "-"], capture_output=True, text=True, check=False)
    if result.returncode and not ("404" in result.stderr or "Not Found" in result.stderr):
        raise BootstrapError(f"reading {uri} failed: {result.stderr.strip()}")
    return "" if result.returncode else result.stdout


def _bucket() -> str:
    if not (bucket := os.environ.get("IMAGES_BUCKET")):
        raise BootstrapError("IMAGES_BUCKET names the update bucket: platform/aws/images's output `bucket`")
    return bucket
