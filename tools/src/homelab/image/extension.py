"""System extensions: a workload's packages over an image-based image's tree, built by mkosi with the
`sysext` profile and the extension's own, and released at a cadence of their own.

The lock records what each was last released from, for each image it's built over: the hash of what its build
reads, and the packages it adds, as apt resolves them over the image's tree, each at its file's hash. Only a
moved lock rebuilds one, at upstream's version and a rebuild count, as Arch's pkgrel: a dependency the base
provides moves with the base, under Debian's ABI, while one the extension bundles is a copy only a rebuild
updates."""

import hashlib
import json
import os
import re
import shutil
import subprocess
import tomllib
from dataclasses import dataclass
from pathlib import Path

import tomli_w

from ..bootstrap.shell import BootstrapError, say
from ..repo import Repo
from . import assemble, build, builder, card, images as catalog, publish, signing, snapshot, test
from .images import Image
from .test import _check, _fresh, _report
from .vm import Vm

PROFILE = "sysext"
# As dpkg names the architectures mkosi does
DEBIAN_ARCHITECTURES = {"x86-64": "amd64", "arm64": "arm64"}

# apt's answer to what installing the packages over the base would add, from Debian's archives at the
# snapshot and the vendor's train, and nothing of the builder's own
RESOLVE = r"""
set -eu
for tree in /trees/*; do if [ -d "$tree" ]; then cp -a "$tree/." /; fi; done
mkdir -p /work/state/lists/partial /work/cache/archives/partial /work/parts
architecture=$1
shift
apt() {
  apt-get -q -o Dir::State::status=/base/var/lib/dpkg/status -o Dir::State=/work/state -o Dir::Cache=/work/cache \
    -o Dir::Etc::SourceList=/dev/null -o Dir::Etc::SourceParts=/work/sources -o Dir::Etc::Parts=/work/parts \
    -o APT::Architecture="$architecture" -o APT::Architectures::="$architecture" -o Debug::NoLocking=1 -o APT::Sandbox::User=root \
    -o APT::Install-Recommends=false -o Acquire::ForceHash=SHA256 "$@"
}
apt update >&2
apt --yes --print-uris install "$@" > /work/uris
sed -n "/^'/p" /work/uris
"""

# A machine taking the extension, as it would its release's, from a test's channel instead
INSTALL = """
sudo sh -ec '
mkdir -p /etc/sysupdate.{name}.d
sed "s#^Path=http.*#Path={url}#" /usr/lib/sysupdate.{name}.d/{name}.transfer > /etc/sysupdate.{name}.d/{name}.transfer
/usr/lib/systemd/systemd-sysupdate enable-component {name} >/dev/null
/usr/lib/systemd/systemd-sysupdate --component={name} --verify={verify} update
'
"""

# Where sysupdate reads an extension's versions, and their sums
UPDATES = """
set -eu
rm -rf {into}
mkdir -p {into}
mv /out/signing/extension.raw {into}/{name}_{version}.raw
cd {into}
sha256sum -- *.raw > SHA256SUMS
cat > {name}_{version}.packages
chown -R {owner} /out/extensions
"""

# Every file it holds that links, by what the merged /usr resolves it against: how many, then any that don't
LIBRARIES = """
files=$(sudo sh -c 'systemd-dissect --mtree /var/lib/extensions/{name}.raw.v/{file}' \\
  | awk '$2 == "type=file" && ($3 ~ /mode=0?[0-7]*[1357]$/ || $1 ~ /\\.so(\\.|$)/) {{ sub(/^\\./, "", $1); print $1 }}')
echo "$files" | grep -c .
for f in $files; do ldd "$f" 2>/dev/null | sed "s#^#$f: #"; done | grep "not found" || true
"""

# Every unit it holds, a template by an instance of it
UNITS = """
sudo sh -c 'systemd-dissect --list /var/lib/extensions/{name}.raw.v/{file}' \\
  | sed -n 's#^usr/lib/systemd/system/\\([^/]*\\.\\(service\\|socket\\|timer\\|path\\|target\\|mount\\)\\)$#\\1#p' \\
  | sed 's/@\\./@check./' \\
  | while read -r unit; do echo "$unit $(systemctl show -P LoadState "$unit")"; done
"""


# A train's newest release and its digest, once its publisher is found to have signed it
NEWEST = """
set -eu
tag=$(skopeo list-tags "docker://$1" | python3 -c '
import json, re, sys
tags = [t for t in json.load(sys.stdin)["Tags"] if re.fullmatch(re.escape(sys.argv[1]) + r"\\.\\d+", t)]
print(max(tags, key=lambda t: int(t.rsplit(".", 1)[1])))' "$2")
digest=$(skopeo inspect --raw "docker://$1:$tag" | sha256sum | cut -d" " -f1)
cosign verify --certificate-identity "$3" --certificate-oidc-issuer "$4" "$1@sha256:$digest" > /dev/null
echo "$tag $digest"
"""

# Files out of an image, by the digest it was locked at, into /usr/bin of a tree
UNPACK = """
set -eu
image=$1 architecture=$2 owner=$3; shift 3
work=$(mktemp -d)
skopeo copy --quiet --override-arch "$architecture" "docker://$image" "dir:$work"
mkdir -p /out/usr/bin
for layer in $(python3 -c 'import json, sys; print(*(l["digest"][7:] for l in json.load(open(sys.argv[1]))["layers"]))' \\
    "$work/manifest.json"); do
  mkdir "$work/tree-$layer"
  tar --extract --file "$work/$layer" --directory "$work/tree-$layer"
  for file; do [ ! -f "$work/tree-$layer$file" ] || install -m 0755 "$work/tree-$layer$file" /out/usr/bin/; done
done
for file; do test -f "/out/usr/bin/${file##*/}"; done
chown -R "$owner" /out
"""


@dataclass(frozen=True)
class Release:
    """A program its project releases only as a signed container image, and who signs it."""
    image: str
    train: str
    identity: str
    issuer: str
    files: tuple[str, ...]


@dataclass(frozen=True)
class Extension:
    name: str
    images: tuple[str, ...]
    # Whose upstream version it's released at
    package: str
    packages: tuple[str, ...]
    snapshot: str | None
    sandbox_trees: tuple[Path, ...]
    # Our own beside its packages, by where it holds each: a role's, which a package-managed host takes from it
    files: tuple[tuple[str, Path], ...]
    # What its build reads, besides the packages it resolves to
    inputs: tuple[Path, ...]
    release: Release | None = None

    def args(self, image: Image) -> list[str]:
        # Its release file is named by its output, which systemd-sysext looks for under any version: bare, here,
        # since a profile's Output=%i expands before the extension's own sets the name
        return ["--architecture", image.architecture, "--profile", PROFILE, "--profile", self.name,
                "--output", self.name]


def register(verbs) -> None:
    extension = verbs.add_parser(
        "extension", help="build and test system extensions",
        description=__doc__.split("\n\n")[0],
    )
    subverbs = extension.add_subparsers(dest="extension_verb", required=True)

    lock = subverbs.add_parser(
        "lock", help="resolve what each extension adds over its images, and record it",
        description="Builds each image's tree, resolves what the extension would add over it, and writes the lock "
        "where that or the extension's own files moved, at its next version.",
    )
    lock.add_argument("names", nargs="*", help="extensions in images/extensions.toml (default: every one)")
    lock.add_argument("--check", action="store_true", help="write nothing, and fail if any would be rebuilt")
    _add_image(lock)
    lock.set_defaults(run=_lock)

    built = subverbs.add_parser(
        "build", help="build an extension at its locked version",
        description=f"Builds the extension over each of its images' trees, into {builder.CACHE}/<image>/extensions/"
        "<extension>/, refusing a lock that no longer resolves.",
    )
    built.add_argument("name", help="an extension in images/extensions.toml, e.g. pdns-recursor")
    build.add_sign(built)
    _add_image(built)
    built.set_defaults(run=_build)

    joined = subverbs.add_parser(
        "assemble", help="join a release's verity signature",
        description="Joins the signature the release key answered the build's request with, "
        f"{builder.CACHE}/<image>/signing/signatures-1.json, and lays out its update files, their sums unsigned.",
    )
    joined.add_argument("name", help="an extension in images/extensions.toml, e.g. pdns-recursor")
    joined.add_argument("--image", required=True, help="the image it was built over")
    joined.set_defaults(run=_assemble)

    published = subverbs.add_parser(
        "publish", help="publish an extension's build to its canary channels",
        description=f"Adds the extension built in the cache to each of its images' canary channels, keeping their "
        f"newest {publish.KEEP} versions. The bucket is IMAGES_BUCKET.",
    )
    published.add_argument("name", help="an extension in images/extensions.toml, e.g. pdns-recursor")
    _add_image(published)
    publish.add_stage(published, "asks for stable's too, to promote it with")
    published.set_defaults(run=_publish)

    promoted = subverbs.add_parser(
        "promote", help="promote a version of an extension from canary to stable",
        description="Copies a version from each of the extension's images' canary channels to stable.",
    )
    promoted.add_argument("name", help="an extension in images/extensions.toml, e.g. pdns-recursor")
    promoted.add_argument("version", help="a version canary has, e.g. 5.4.9-1")
    _add_image(promoted)
    publish.add_stage(promoted, "asks for nothing where the answer its release was given still holds")
    promoted.set_defaults(run=_promote)

    test = subverbs.add_parser(
        "test", help="boot an image with its extensions merged and check what they hold",
        description="Boots the image's build as a new VM, installs its built extensions through their sysupdate "
        "components, and checks each merges at boot, its users exist, its units load, and everything in it links.",
    )
    test.add_argument("image", help="an image-based image in images/images.toml, e.g. ymir-amd64-vm")
    test.add_argument("names", nargs="*", help="its extensions to merge (default: every one built for it)")
    test.add_argument("--playbook", type=Path, action="append",
                      help="a playbook to run against each new VM, as host `build`, twice: the second must change "
                      "nothing. Each gets a VM of its own")
    build.add_sign(test)
    test.set_defaults(run=_test)


def _add_image(parser) -> None:
    parser.add_argument("--image", help="one of the extension's images alone, as a runner of its architecture builds it")


def _images(extension: Extension, image: str | None) -> tuple[str, ...]:
    if image and image not in extension.images:
        raise BootstrapError(f"{extension.name} isn't built over {image}: images/extensions.toml")
    return (image,) if image else extension.images


def channel(image: str, name: str) -> publish.Channel:
    """Where an image's machines take the extension from."""
    return publish.Channel(f"{image}/extensions/{name}", rf"{re.escape(name)}_(.+)\.raw", r"\d+(\.\d+)*-\d+")


def load(images: Path, name: str) -> Extension:
    entries = catalog.extensions(images)
    if name not in entries:
        raise BootstrapError(f"{name!r} is not an extension in {images / 'extensions.toml'}")
    entry = entries[name]
    image = catalog.load(images, entry["images"][0])
    config = catalog.summary(images, "--architecture", image.architecture, "--profile", PROFILE, "--profile", name)
    if config["ImageId"] != name:
        raise BootstrapError(f"the {name} profile makes {config['ImageId']!r}: its ImageId= is its name")
    trees = tuple(images / Path(t["Source"]).relative_to("/images") for t in config["SandboxTrees"]
                  if t["Source"].startswith("/images/"))
    files = tuple((dest, images.parent / source) for dest, source in entry.get("files", {}).items())
    return Extension(
        name=name, images=tuple(entry["images"]), package=entry["package"], packages=tuple(config["Packages"]),
        snapshot=config["Snapshot"], sandbox_trees=trees, files=files,
        # The release key's certificate too: an extension signed by a new key is a new release
        inputs=(images / "mkosi.profiles" / PROFILE, images / "mkosi.profiles" / name, *trees,
                *(source for _, source in files), images / "secure-boot" / "db.crt"),
        release=Release(**{**entry["release"], "files": tuple(entry["release"]["files"])}) if "release" in entry else None,
    )


def _lockfile(images: Path) -> Path:
    return images / "extensions.lock"


def read_lock(images: Path) -> dict:
    path = _lockfile(images)
    return tomllib.loads(path.read_text()) if path.exists() else {}


def write_lock(images: Path, lock: dict) -> None:
    header = "# What each extension was last released from: `homelab image extension lock` writes it\n\n"
    _lockfile(images).write_text(header + tomli_w.dumps(dict(sorted(lock.items())), multiline_strings=True))


def tree(images: Path, image: Image) -> Path:
    """The image's tree as its build lays it out, before any boot chain, built again unless its inputs are
    unchanged: what an extension is built over."""
    path = builder.OUTPUT / f"{image.name}-tree"
    stamp = path.with_suffix(".inputs")
    inputs = build._fingerprint(images.parent, *build.BAKE_INPUTS, *_base_inputs(images))
    if path.is_dir() and stamp.is_file() and stamp.read_text() == inputs:
        return path
    build.bake(images, image.architecture)
    say(f"laying out {image.name}'s tree")
    stamp.unlink(missing_ok=True)
    build._clear(path.name)
    out = builder.CACHE / image.name
    builder.mkosi(images, *image.args, "--image-version", "dev", "--format", "directory", "--output", path.name,
                  "--bootable", "no", "--secure-boot", "no", "--verity", "disabled", "--sign-expected-pcr", "no",
                  *snapshot.sandbox(image.snapshot, image.sandbox_trees, out), "build", mounts={out: "/out"})
    stamp.write_text(inputs)
    return path


def _base_inputs(images: Path) -> list[str]:
    """Everything of images/ but the extensions'."""
    names = set(catalog.extensions(images)) | {PROFILE}
    paths = [p for p in images.iterdir() if p.name not in {"mkosi.profiles", "vendors", "extensions.toml",
                                                           "extensions.lock"}]
    paths += [p for p in (images / "mkosi.profiles").iterdir() if p.name not in names]
    return [str(p.relative_to(images.parent)) for p in sorted(paths)]


def released(extension: Extension) -> list[str]:
    """Its train's newest signed release, as `package=version sha256`, an image's digest being its hash."""
    if not (release := extension.release):
        return []
    tag, digest = builder.run_in({}, "sh", "-c", NEWEST, "newest", release.image, release.train, release.identity,
                                 release.issuer, capture=True).split()
    return [f"{extension.package}={tag.removeprefix('v')} {digest}"]


def resolve(images: Path, extension: Extension, image: Image) -> list[str]:
    """What building the extension over the image's tree would add, as `package=version sha256`."""
    base = tree(images, image)
    work = builder.CACHE / "resolve" / extension.name
    if work.exists():
        builder.run_in({work.parent: "/parent"}, "rm", "-rf", f"/parent/{work.name}")
    (work / "sources").mkdir(parents=True)
    debian = (f"Types: deb\nURIs: http://deb.debian.org/debian\nSuites: {image.release}\nComponents: main\n"
              "Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg\n\n"
              f"Types: deb\nURIs: http://deb.debian.org/debian-security\nSuites: {image.release}-security\n"
              "Components: main\nSigned-By: /usr/share/keyrings/debian-archive-keyring.gpg\n")
    keys = snapshot.shipped(extension.sandbox_trees)
    sources = [debian] + [p.read_text() for t in extension.sandbox_trees
                          for p in sorted(t.glob("etc/apt/sources.list.d/*.sources"))]
    for i, text in enumerate(sources):
        (work / "sources" / f"{i}.sources").write_text(
            snapshot.pinned(text, extension.snapshot, keys) if extension.snapshot else text)
    mounts = {work: "/work", base: "/base:ro",
              **{t: f"/trees/{i}:ro" for i, t in enumerate(extension.sandbox_trees)}}
    added = builder.run_in(mounts, "sh", "-c", RESOLVE, "resolve", DEBIAN_ARCHITECTURES[image.architecture],
                           *extension.packages, capture=True)
    # 'URI' name_version_architecture.deb size SHA256:hash
    files = [line.split()[1:] for line in added.splitlines()]
    return sorted(f"{name}={version.replace('%3a', ':')} {digest.removeprefix('SHA256:')}"
                  for file, _, digest in files for name, version, _ in [file.split("_")])


def entry(images: Path, extension: Extension, image: Image) -> dict:
    return {"inputs": build._fingerprint(images.parent, *(str(p.relative_to(images.parent)) for p in extension.inputs)),
            "packages": sorted(resolve(images, extension, image) + released(extension))}


def next_version(extension: Extension, locked: dict, entries: dict[str, dict]) -> str | None:
    """The version entries are released at, or None if the lock already holds them."""
    if locked and all(locked.get(image) == entries[image] for image in entries):
        return None
    upstream = _upstream(extension.package, next(iter(entries.values()))["packages"])
    if locked and locked["version"].rsplit("-", 1)[0] == upstream:
        return f"{upstream}-{int(locked['version'].rsplit('-', 1)[1]) + 1}"
    return f"{upstream}-1"


def _upstream(package: str, packages: list[str]) -> str:
    """Upstream's version of the package, without Debian's epoch or revision."""
    for line in packages:
        name, version = line.split(" ")[0].split("=", 1)
        if name == package:
            return re.sub(r"^\d+:", "", version).rsplit("-", 1)[0]
    raise BootstrapError(f"{package} isn't among what it adds: {packages}")


def _lock(args) -> int:
    images = builder.ensure()
    lock = read_lock(images)
    moved = []
    for name in args.names or list(catalog.extensions(images)):
        extension = load(images, name)
        entries = {}
        if args.image and args.image not in extension.images:
            continue
        for image_name in _images(extension, args.image):
            say(f"resolving {name} over {image_name}")
            entries[image_name] = entry(images, extension, catalog.load(images, image_name))
        if version := next_version(extension, lock.get(name, {}), entries):
            _describe(name, lock.get(name, {}), entries, version)
            moved.append(name)
            lock[name] = {**lock.get(name, {}), "version": version, **entries}
    if args.check:
        return 1 if moved else 0
    if moved:
        write_lock(images, lock)
    say(f"{', '.join(moved)} moved" if moved else "nothing moved")
    return 0


def _describe(name: str, locked: dict, entries: dict[str, dict], version: str) -> None:
    say(f"{name} {locked.get('version', '(new)')} -> {version}")
    for image, now in entries.items():
        was = locked.get(image, {"inputs": None, "packages": []})
        if locked and was["inputs"] != now["inputs"]:
            print(f"  {image}: its files changed")
        for line in sorted(set(was["packages"]) ^ set(now["packages"])):
            print(f"  {image}: {'+' if line in now['packages'] else '-'}{line}")


def _build(args) -> int:
    images = builder.ensure()
    extension = load(images, args.name)
    locked = read_lock(images).get(extension.name)
    if not locked:
        raise BootstrapError(f"{extension.name} isn't locked: `homelab image extension lock {extension.name}`")
    for image_name in _images(extension, args.image):
        image = catalog.load(images, image_name)
        if entry(images, extension, image) != locked[image_name]:
            raise BootstrapError(f"{extension.name}'s lock no longer resolves over {image_name}: "
                                 f"`homelab image extension lock {extension.name}`")
        _build_over(images, extension, image, locked["version"], locked[image_name]["packages"], args.sign)
    return 0


def _build_over(images: Path, extension: Extension, image: Image, version: str, packages: list[str],
                sign: str) -> None:
    """Built unsigned, then signed by the build's own key, or asks for the release key's signature."""
    say(f"building {extension.name} {version} over {image.name}")
    out = builder.CACHE / image.name
    signing.keys(images, out, sign)
    keys = ["--verity", "defer", "--verity-certificate", "/out/keys/db.crt",
            "--split-artifacts", "roothash,repart-definitions"]
    base = tree(images, image)
    build._clear(extension.name)
    staged = out / "extension-files" / extension.name
    shutil.rmtree(staged, ignore_errors=True)
    for dest, source in extension.files:
        (staged / dest.lstrip("/")).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, staged / dest.lstrip("/"))
    installed = packages
    if release := extension.release:
        ours = next(p for p in packages if p.startswith(f"{extension.package}="))
        installed = [p for p in packages if p != ours]
        builder.run_in({staged: "/out"}, "sh", "-c", UNPACK, "unpack", f"{release.image}@sha256:{ours.split(' ')[1]}",
                       DEBIAN_ARCHITECTURES[image.architecture], signing.USER, *release.files)
    files = ["--extra-tree", f"/out/extension-files/{extension.name}:/"] if staged.exists() else []
    files += ["--environment", f"EXTENSION_PACKAGES={' '.join(p.split('=', 1)[0] for p in installed)}"]
    builder.mkosi(images, *extension.args(image), "--image-version", version, "--base-tree", f"/cache/output/{base.name}",
                  "--workspace-directory", "/cache/workspace", *keys, *files,
                  *snapshot.sandbox(extension.snapshot, extension.sandbox_trees, out), "build",
                  mounts={out: "/out"})
    listed = builder.OUTPUT / f"{extension.name}_{version}.packages"
    built = {"=".join(line.split(" ", 1)) for line in listed.read_text().splitlines()}
    beneath = builder.run_in({base: "/base:ro"}, "dpkg-query", "--admindir=/base/var/lib/dpkg", "--show",
                             "--showformat", "${Package}=${Version}\n", capture=True).split()
    added = sorted(built - set(beneath))
    if added != (named := [p.split(" ")[0] for p in installed]):
        raise BootstrapError(f"{extension.name} added {sorted(set(added) ^ set(named))} other than its lock says")
    _check_downloads(builder.CACHE / "packages" / "cache" / "apt" / "archives", installed,
                     DEBIAN_ARCHITECTURES[image.architecture])
    listed.unlink()
    assemble.prepare_extension(out, extension.name)
    if sign == "test":
        signing.sign_locally(out, 1)
        _assembled(images, extension, image, version, packages, sign)
    else:
        say(f"built {extension.name}, unsigned: {out / signing.WORK / 'request-1.json'} asks for its signature")


def _check_downloads(archives: Path, packages: list[str], architecture: str) -> None:
    """What the build installed is what was locked: a vendor's index can change between the two, and its key may
    not be its own."""
    for line in packages:
        package, sha256 = line.split(" ")
        stem = package.replace("=", "_", 1).replace(":", "%3a")
        files = [f for a in (architecture, "all") if (f := archives / f"{stem}_{a}.deb").is_file()]
        if not files or any(hashlib.sha256(f.read_bytes()).hexdigest() != sha256 for f in files):
            raise BootstrapError(f"{package} isn't the file its lock names: {files or f'nothing in {archives}'}")


def _assemble(args) -> int:
    images = builder.ensure()
    extension = load(images, args.name)
    image = catalog.load(images, args.image)
    locked = read_lock(images)[extension.name]
    _assembled(images, extension, image, locked["version"], locked[image.name]["packages"], "release")
    return 0


def _assembled(images: Path, extension: Extension, image: Image, version: str, packages: list[str],
               sign: str) -> None:
    """Its signature joined, where sysupdate reads it, its sums signed by the build's own key."""
    out = builder.CACHE / image.name
    assemble.join_extension(images, image, out)
    into = f"/out/extensions/{extension.name}"
    builder.run_in({out: "/out"}, "sh", "-ec", UPDATES.format(
        name=extension.name, version=version, into=into, owner=signing.USER), input="\n".join(packages) + "\n")
    if sign == "test":
        build.sign_sums(out, out / "extensions" / extension.name)
    say(f"built {out / 'extensions' / extension.name / f'{extension.name}_{version}.raw'}")


def _publish(args) -> int:
    images = builder.ensure()
    extension = load(images, args.name)
    for image in _images(extension, args.image):
        out = builder.CACHE / image
        if not args.stage:
            publish.finish(out)
            continue
        sums = (out / "extensions" / extension.name / "SHA256SUMS").read_text()
        signing.keys(images, out, "release")
        publish.stage(channel(image, extension.name), out, "canary", sums,
                      {name: f"extensions/{extension.name}/{name}" for name in publish.names(sums)})
        publish.stage_ahead(channel(image, extension.name), out, sums)
    return 0


def _promote(args) -> int:
    images = builder.ensure()
    extension = load(images, args.name)
    for name in _images(extension, args.image):
        out = builder.CACHE / name
        if args.stage:
            signing.keys(images, out, "release")
            publish.promote(channel(name, extension.name), args.version, out)
        else:
            publish.finish(out)
    return 0


def _test(args) -> int:
    images = builder.ensure()
    image = catalog.load(images, args.image)
    out = builder.CACHE / image.name
    disk = out / f"{image.name}.{image.format}"
    if not image.image_based or not disk.is_file():
        raise BootstrapError(f"no image-based build at {disk}: `homelab image build {image.name}`")
    built = {p.parent.name: p for p in (out / "extensions").glob("*/*.raw")}
    names = args.names or sorted(built)
    if missing := [n for n in names if n not in built]:
        raise BootstrapError(f"not built for {image.name}: {missing}")
    if image.boot.board:
        if args.playbook:
            raise BootstrapError(f"qemu's {image.boot.board} has no network, so no playbook can reach it")
        return _report(f"{image.name} with {', '.join(names)}", _card(image, out, disk, names, built))
    failures = []
    for playbook in args.playbook or [None]:
        failures += _boot(image, out, disk, names, built, playbook, verify=args.sign == "test")
    return _report(f"{image.name} with {', '.join(names)}", failures)


# What an extension on a card keeps, which the card's own checks report: each one's, in /var/lib/extensions
CARD_CHECKS = r"""
units() {
  systemd-dissect --list "$1" \
    | sed -n 's#^usr/lib/systemd/system/\([^/]*\.\(service\|socket\|timer\|path\|target\|mount\)\)$#\1#p' \
    | sed 's/@\./@check./' | while read -r unit; do echo "$unit $(systemctl show -P LoadState "$unit")"; done
}
unlinked() {
  systemd-dissect --mtree "$1" \
    | awk '$2 == "type=file" && ($3 ~ /mode=0?[0-7]*[1357]$/ || $1 ~ /\.so(\.|$)/) { sub(/^\./, "", $1); print $1 }' \
    | while read -r f; do ldd "$f" 2>/dev/null | sed "s#^#$f: #"; done | grep "not found"
}
users() {
  awk '$1 == "u" { print "passwd", $2 } $1 == "g" { print "group", $2 }' "/usr/lib/sysusers.d/$1.conf" 2>/dev/null \
    | while read -r db name; do getent "$db" "$name" >/dev/null || echo "$name"; done
}
check "it's running with them merged, with no unit failed" '[ -z "$(failed)" ]'
for raw in /var/lib/extensions/*.raw.v/*.raw; do
  name=${raw##*/}; name=${name%%_*}
  check "$name is merged at boot" "systemd-sysext status | grep -qw $name"
  check "$name's users and groups exist" "[ -z \"\$(users $name)\" ]"
  check "$name's units load" "[ -n \"\$(units $raw)\" ] && ! units $raw | grep -qv ' loaded\$'"
  check "$name's executables and libraries link" "[ -z \"\$(unlinked $raw)\" ]"
done
"""


def _card(image: Image, out: Path, disk: Path, names: list[str], built: dict[str, Path]) -> list[str]:
    """A card with the extensions in /var, as sysupdate installs them, booted on the board qemu emulates, its checks
    reported on its console."""
    work = _fresh(out)
    var = work / "var"
    for name in names:
        into = var / "lib" / "extensions" / f"{name}.raw.v"
        into.mkdir(parents=True)
        shutil.copyfile(built[name], into / built[name].name)
    say(f"booting it on qemu's {image.boot.board} with {', '.join(names)}")
    verdicts, ended = card.checked(work, disk, image.architecture, image.boot.board, CARD_CHECKS, test.CARD_SIZE,
                                   test.CARD_PATIENCE, var=var)
    builder.run_in({out: "/out"}, "sh", "-c", "cp /out/test/serial.log /out/extensions.serial.log; rm -rf /out/test")
    failures = [f for ok, what in verdicts for f in _check(what, ok, "")]
    return failures + _check("the checks ran to their end", ended and bool(verdicts),
                             f"see {out / 'extensions.serial.log'}")


def _boot(image: Image, out: Path, disk: Path, names: list[str], built: dict[str, Path],
          playbook: Path | None, verify: bool) -> list[str]:
    """A new VM taking the extensions, checked, and the playbook run against it twice, the second changing nothing.
    A release's sums are signed once it's tested, so sysupdate takes them unverified: its verity's still checked."""
    work = _fresh(out)
    vm = Vm(work, "test", image.boot, mounts={out: "/image:ro"}, log=out / "extensions.serial.log")
    failures = []
    try:
        builder.run_in(vm.mounts, "qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2",
                       "-b", f"/image/{disk.name}", "/work/disk.qcow2", "8G")
        vm.start("disk.qcow2")
        vm.wait_for_ssh()
        # Once the boot is assessed, or it keeps what's installed before then as if it had tried it
        vm.ssh("systemctl is-system-running --wait >/dev/null || true")
        url = vm.serve("/image/extensions")
        for name in names:
            vm.ssh(INSTALL.format(name=name, url=f"{url}{name}/", verify="yes" if verify else "no"))
            installed = vm.ssh(f"sudo ls /var/lib/extensions/{name}.raw.v 2>&1 || true").split()
            failures += _check(f"sysupdate installs {name} once its component is enabled, to be tried",
                               installed == [_tried(built[name].name)], " ".join(installed))
        vm.reboot()
        vm.ssh("systemctl is-system-running --wait >/dev/null || true")
        for name in names:
            kept = vm.ssh(f"sudo ls /var/lib/extensions/{name}.raw.v 2>&1 || true").split()
            failures += _check(f"{name} is kept once the host is healthy", kept == [built[name].name], " ".join(kept))
        merged = vm.ssh("systemd-sysext status --no-pager")
        for name in names:
            failures += _extension(vm, name, built[name].name, merged)
        state = vm.ssh("systemctl is-system-running || true").strip()
        failures += _check("it's running with them merged, with no unit failed", state == "running",
                           state + "\n" + vm.ssh("systemctl --failed --no-legend --plain || true"))
        if playbook:
            extra = {"extensions_enabled": names, "extensions_url": url}
            first = _play(vm, playbook, extra, out / f"{playbook.stem}.first.log")
            if first is None:
                (out / f"{playbook.stem}.journal.log").write_text(vm.ssh(
                    "systemctl --failed --no-pager; sudo journalctl -b --no-pager -n 400 || true"))
            failures += _check(f"{playbook.name} runs", first is not None,
                               f"see {out / f'{playbook.stem}.first.log'} and its journal.log")
            if first is not None:
                again = _play(vm, playbook, extra, out / f"{playbook.stem}.second.log")
                failures += _check(f"{playbook.name} changes nothing run again", again == 0,
                                   f"{again} changed: see {out / f'{playbook.stem}.second.log'}")
        failures += _refreshed(vm, names, built)
    finally:
        vm.remove()
        builder.run_in({out: "/out"}, "sh", "-c", "cp /out/test/serial.log /out/extensions.serial.log; rm -rf /out/test")
    return failures


def _play(vm: Vm, playbook: Path, extra: dict, log: Path) -> int | None:
    """How many tasks the playbook changed on the VM, as the trees run it, or None if it failed."""
    ansible = Repo.discover().root / "ansible"
    env = os.environ | {
        "ANSIBLE_ROLES_PATH": str(ansible / "roles"),
        "ANSIBLE_COLLECTIONS_PATH": f"{ansible / 'collections'}:{Path.home() / '.ansible/collections'}",
        "ANSIBLE_PIPELINING": "true",
        "ANSIBLE_INTERPRETER_PYTHON": "auto_silent",
        "ANSIBLE_FORCE_HANDLERS": "true",
        "ANSIBLE_HOST_KEY_CHECKING": "false",
    }
    with open(log, "w") as stream:
        result = subprocess.run(
            ["ansible-playbook", "-i", str(vm.inventory()), "-i", str(ansible / "baseline"), str(playbook.resolve()),
             "--extra-vars", json.dumps(extra)], env=env, stdout=stream, stderr=subprocess.STDOUT, check=False)
    recap = re.search(r"^build\s*:.*changed=(\d+)", log.read_text(), re.MULTILINE)
    return int(recap[1]) if result.returncode == 0 and recap else None


def _tried(file: str) -> str:
    """An extension's file as sysupdate installs it, with one try left until health-check keeps it."""
    return f"{file.removesuffix('.raw')}+1-0.raw"


WINDOW = "sudo systemctl start --no-block systemd-sysupdate-reboot.service"

FAILING = ("sudo sh -c 'mkdir -p /etc/systemd/system/health-check.service.d"
           " && printf \"[Service]\\nEnvironment=HEALTH_CHECK=false\\nTimeoutStartSec=5\\n\""
           " > /etc/systemd/system/health-check.service.d/50-check.conf && systemctl daemon-reload'")


def _refreshed(vm: Vm, names: list[str], built: dict[str, Path]) -> list[str]:
    """A newer version of each, installed, taken by the reboot window, and each kept once the host is healthy.
    Then one after that its check fails, rejected for the one before"""
    for name in names:
        file = built[name].name
        vm.ssh(f"sudo cp /var/lib/extensions/{name}.raw.v/{file} "
               f"/var/lib/extensions/{name}.raw.v/{_tried(file.removesuffix('.raw') + '.1.raw')}")
    vm.reboot(WINDOW)
    state = vm.ssh("systemctl is-system-running --wait || true").strip()
    failed = _check("the reboot window takes a newer extension, with no unit failed", state == "running",
                    state + "\n" + vm.ssh("systemctl --failed --no-legend --plain || true"))
    versions = {name: built[name].name.removesuffix(".raw") for name in names}
    kept = {name: vm.ssh(f"sudo ls /var/lib/extensions/{name}.raw.v").split() for name in names}
    failed += _check("each newer one is kept once the host is healthy",
                     all(f"{v}.1.raw" in kept[name] for name, v in versions.items()), str(kept))
    return failed + _rejected(vm, versions)


def _rejected(vm: Vm, versions: dict[str, str]) -> list[str]:
    """A newer version again, which the host's check fails: marked bad, and the one before merged by the next boot."""
    for name, version in versions.items():
        vm.ssh(f"sudo cp /var/lib/extensions/{name}.raw.v/{version}.1.raw "
               f"/var/lib/extensions/{name}.raw.v/{_tried(version + '.2.raw')}")
    vm.ssh(FAILING)
    boots = len(vm.ssh("sudo journalctl --list-boots --no-pager").splitlines())
    vm.reboot(WINDOW)
    back = vm.wait_until(f"[ $(sudo journalctl --list-boots --no-pager | wc -l) -ge {boots + 2} ]"
                         " && { systemctl is-system-running --wait >/dev/null; true; }")
    found = {name: vm.ssh(f"sudo ls /var/lib/extensions/{name}.raw.v").split() for name in versions}
    log = vm.ssh("sudo journalctl -b -1 -u health-check-failed.service --no-pager -o cat || true")
    failed = _check("a newer one the host's check fails is marked bad, and the host reboots",
                    back and all(f"{v}.2+0-1.raw" in found[name] for name, v in versions.items())
                    and "booting the ones before" in log, f"{found}\n{log}")
    merged = vm.ssh("sudo journalctl -b --no-pager -o cat -t '(sd-merge)' | grep 'Using extensions' || true")
    failed += _check("and the one before it merged again",
                     all(f"{v}.1.raw" in merged for v in versions.values()), merged)
    vm.ssh("sudo sh -c 'rm /etc/systemd/system/health-check.service.d/50-check.conf && systemctl daemon-reload"
           " && systemctl reset-failed health-check.service'")
    return failed


def _extension(vm: Vm, name: str, file: str, merged: str) -> list[str]:
    failed = _check(f"{name} is merged at boot", re.search(rf"\b{re.escape(name)}\b", merged) is not None, merged)
    users = vm.ssh(f"cat /usr/lib/sysusers.d/{name}.conf 2>/dev/null || true").splitlines()
    for kind, user in (line.split()[:2] for line in users if line.split()[:1] in (["u"], ["g"])):
        found = vm.ssh(f"getent {'passwd' if kind == 'u' else 'group'} {user} || true").strip()
        failed += _check(f"{name}'s {'user' if kind == 'u' else 'group'} {user} exists", bool(found), found)
    units = vm.ssh(UNITS.format(name=name, file=file)).splitlines()
    unloaded = [u for u in units if not u.endswith(" loaded")]
    failed += _check(f"{name}'s {len(units)} units load", bool(units) and not unloaded, "\n".join(unloaded or units))
    count, *unlinked = vm.ssh(LIBRARIES.format(name=name, file=file)).strip().splitlines()
    return failed + _check(f"all {count} of {name}'s executables and libraries link", int(count) > 0 and not unlinked,
                           "\n".join(unlinked))
