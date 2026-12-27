"""An image: its distribution's tree, baked by the baseline once per architecture, then built by mkosi
with the image's family and target over it, as a tree on its disk or as a signed image."""

import hashlib
import os
import random
import shutil
import subprocess
import time
import uuid
from pathlib import Path

import ansible_mitogen
import yaml

from ..bootstrap.shell import BootstrapError, run, say
from ..repo import Repo
from . import assemble, builder, images as catalog, signing, snapshot
from .images import Bake, Image
from .vm import SSH_OPTIONS, VSOCK_PROXY

# What a bake is a function of, so a change to any bakes again, and what CI keys its cache by. Not the CIS
# role as installed, which records when: homelab.debian pins its version
BAKE_INPUTS = ("images/mkosi.conf", "images/mkosi.conf.d/debian", "images/mkosi.profiles/bake",
               "ansible/baseline.yml", "ansible/baseline", "ansible/collections", "ansible/requirements.yml")

# A login nothing in the bake's tree makes, which the seal removes with whatever else a credential made
BAKE_LOGIN = """\
d /home/debian 0700 debian debian -
d /home/debian/.ssh 0700 debian debian -
f /home/debian/.ssh/authorized_keys 0600 debian debian - {key}\\n
f /etc/sudoers.d/90-credentials 0440 root root - debian ALL=(ALL) NOPASSWD:ALL\\n
"""

# One root session: the login the seal removes is gone before the tar starts. Not the journal, which this
# boot's journald still writes. A failed seal exits 2, since 1 is tar's for a file changed as it was read
SEAL_AND_TAR = ("sudo sh -c '/usr/lib/homelab/seal >&2 || exit 2"
                "; exec tar --create --numeric-owner --xattrs --acls --one-file-system"
                " --exclude=\"./var/log/journal/*\" --directory / .'")

# Versions' files together, where sysupdate reads them, and their sums: $1 the directory, the rest what it takes
CHANNEL = """
set -eu
into=$1; shift
# Emptied in place: a test serves it by a bind mount
mkdir -p "$into"
find "$into" -mindepth 1 -delete
for from in "$@"; do find "$from" -maxdepth 1 -type f ! -name 'SHA256SUMS*' -exec cp -t "$into" {} +; done
cd "$into"
sha256sum -- * > SHA256SUMS
chown -R "$OWNER" "$into"
"""


# Each system extension built for the image, a sysupdate component of its own that a machine enables to take it
COMPONENT = """[Component]
Description=The {name} system extension
Enabled=false
"""
TRANSFER = """[Source]
Type=url-file
Path=https://images.invalid/{family}/extensions/{name}/stable/
MatchPattern={name}_@v.%M.raw

[Target]
Type=regular-file
Path=/var/lib/extensions/{name}.raw.v
MatchPattern={name}_@v+@l-@d.raw {name}_@v+@l.raw {name}_@v.raw
Mode=0444
# Tried once: health-check keeps it, or marks it bad and takes the one before
TriesLeft=1
TriesDone=0
# A bad one keeps its slot until a newer one, which mustn't take the slot of the last good one
InstancesMax=3
"""


def register(verbs) -> None:
    build = verbs.add_parser(
        "build", help="build an image",
        description="Bakes the image's distribution for its architecture, unless the bake is current, then "
        f"builds the image over it with mkosi, into {builder.CACHE}/<image>/<image>.<format>, with its "
        "package manifest beside it.",
    )
    build.add_argument("image", help="an image in images/images.toml, e.g. debian-13-amd64-vm")
    build.add_argument("--version", default="dev", help="what its release file names it (default: dev)")
    add_sign(build)
    build.set_defaults(run=_build)

    joined = verbs.add_parser(
        "assemble", help="join a round of an image-based release's signatures",
        description="Joins the signatures the release key answered the build's last request with, "
        f"{builder.CACHE}/<image>/signing/signatures-<round>.json, and asks for the next round's in "
        "request-<round>.json; once it's whole, lays out its disk and update files, as a build with its own key "
        "does, their sums unsigned.",
    )
    joined.add_argument("image", help="an image-based image in images/images.toml, e.g. ymir-amd64-vm")
    joined.set_defaults(run=_assemble)

    bake = verbs.add_parser(
        "bake", help="bake the distribution for an architecture",
        description="Builds the bake with mkosi, boots it, runs the baseline, and seals it into "
        f"{builder.OUTPUT}/bake_<architecture>.tar, which every image of the architecture lays over.",
    )
    bake.add_argument("architecture", help="as mkosi names it, e.g. x86-64")
    bake.add_argument("--inputs", action="store_true",
                      help="print the hash of what it would be baked from, which CI keys its cache by, and bake nothing")
    bake.set_defaults(run=_bake_verb)


def _build(args) -> int:
    images = builder.ensure()
    image = catalog.load(images, args.image)
    bake(images, image.architecture)
    out = builder.CACHE / image.name
    out.mkdir(parents=True, exist_ok=True)
    if image.image_based:
        signing.keys(images, out, args.sign)
        signed(images, image, out, args.version, args.sign)
    else:
        say(f"building {image.name} over its bake")
        _release(images.parent, image, out, args.version)
        _clear(f"{image.name}_{args.version}")
        builder.mkosi(images, *image.args, "--image-version", args.version, "--extra-tree", "/out/release:/",
                      *snapshot.sandbox(image.snapshot, image.sandbox_trees, out), "build", mounts={out: "/out"})
    _collect(image, out, args.version)
    say(f"built {out / f'{image.name}.{image.format}'}")
    return 0


def _assemble(args) -> int:
    images = builder.ensure()
    image = catalog.load(images, args.image)
    out = builder.CACHE / image.name
    if version := assemble.assemble(images, image, out):
        _collect(image, out, version)
        say(f"assembled {out / f'{image.name}.{image.format}'}")
    return 0


def add_sign(parser) -> None:
    parser.add_argument("--sign", choices=("test", "release"), default="test",
                        help="what an image-based image is signed by: the build's own key, here (default), or the "
                        "release key, which `homelab image assemble` asks for, round by round")


def signed(images: Path, image: Image, out: Path, version: str, sign: str, into: str = "updates") -> None:
    """The image-based image at a version, signed whole by the build's own key, its update files in `into`;
    or by the release key, whose first round it asks for."""
    lay_out(images, image, out, version)
    assemble.prepare(images, image, out, version)
    if sign == "test":
        for number in (1, 2):
            signing.sign_locally(out, number)
            assemble.assemble(images, image, out, into)
        sign_sums(out, out / into)


def channel(out: Path, into: str, *sources: str) -> None:
    """Versions' update files together, in out, as a channel holds them, their sums signed by the build's key."""
    builder.run_in({out: "/out"}, "sh", "-c", CHANNEL, "sh", f"/out/{into}", *(f"/out/{s}" for s in sources),
                   env={"OWNER": signing.USER})
    sign_sums(out, out / into)


def sign_sums(out: Path, directory: Path) -> None:
    """A directory's sums, signed by the build's own key."""
    signing.request(out, "sums", {}, (directory / "SHA256SUMS").read_bytes())
    signing.sign_locally(out, "sums")
    (directory / "SHA256SUMS.gpg").write_bytes(signing.sums_signature(out, "sums"))


def _bake_verb(args) -> int:
    if args.inputs:
        print(_fingerprint(Repo.discover().root, *BAKE_INPUTS))
        return 0
    bake(builder.ensure(), args.architecture, force=True)
    return 0


def bake(images: Path, architecture: str, force: bool = False) -> Path:
    """The baked tar, baked again unless what it was baked from is unchanged."""
    recipe = Bake(architecture)
    tar = builder.OUTPUT / recipe.tar
    stamp = tar.with_suffix(".inputs")
    inputs = _fingerprint(images.parent, *BAKE_INPUTS)
    if not force and tar.is_file() and stamp.is_file() and stamp.read_text() == inputs:
        say(f"the {architecture} bake is current")
        return tar
    stamp.unlink(missing_ok=True)
    say(f"building the {architecture} bake")
    _clear(f"bake_{architecture}")
    builder.mkosi(images, "--architecture", architecture, "--profile", "bake", "build")
    work = builder.CACHE / f"bake-{architecture}"
    if work.exists():
        builder.run_in({builder.CACHE: "/cache"}, "rm", "-rf", f"/cache/{work.name}")
    (work / "credentials").mkdir(parents=True)
    key = work / "ssh-key"
    run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "bake", "-f", str(key))
    (work / "credentials" / "sysusers.extra").write_text('u debian - "Debian" /home/debian /bin/bash\nm debian sudo\n')
    (work / "credentials" / "tmpfiles.extra").write_text(
        BAKE_LOGIN.format(key=key.with_suffix(".pub").read_text().strip()))
    (work / "vsock-proxy").write_text(VSOCK_PROXY)

    cid = random.randrange(1 << 16, 1 << 31)
    name = f"homelab-bake-{uuid.uuid4().hex[:12]}"
    ssh = ["ssh", "-i", str(key), *SSH_OPTIONS, "-o", f"ProxyCommand=python3 {work / 'vsock-proxy'} {cid}",
           "debian@bake"]
    say("booting it")
    builder.mkosi(images, "--architecture", architecture, "--profile", "bake", "--vsock-cid", str(cid),
                  "--credential", "/work/credentials", "vm", mounts={work: "/work"}, detach=name,
                  devices=tuple(d for d in ("/dev/kvm", "/dev/vhost-vsock") if os.path.exists(d)))
    try:
        _wait_for(ssh, name)
        _pin_apt(images, architecture, ssh)

        say("baking in the baseline")
        _baseline(images.parent, work, ssh)

        say("sealing it")
        (work / "packages").write_text(run(*ssh, "dpkg-query --show --showformat '${Package} ${Version}\\n'",
                                           capture=True))
        partial = tar.with_suffix(".partial")
        with open(partial, "wb") as stream:
            sealed = subprocess.run([*ssh, SEAL_AND_TAR], stdout=stream, check=False)
        # tar exits 1 for a file that changed as it was read, which the seal's last writes can be
        if sealed.returncode not in (0, 1):
            raise BootstrapError(f"sealing the {architecture} bake failed: see {work / 'serial.log'}")
        partial.rename(tar)
    finally:
        logs = subprocess.run(["docker", "logs", name], capture_output=True, text=True, check=False)
        (work / "serial.log").write_text(logs.stdout + logs.stderr)
        subprocess.run(["docker", "rm", "--force", name], capture_output=True, check=False)
    stamp.write_text(inputs)
    return tar


# Where the seal puts the image's own sources back from
SHIPPED_SOURCES = "/run/homelab/sources"


def _pin_apt(images: Path, architecture: str, ssh: list[str]) -> None:
    """The bake's apt at the snapshot while the baseline installs, so its packages are pinned too."""
    if not (pin := catalog.summary(images, "--architecture", architecture, "--profile", "bake")["Snapshot"]):
        return
    say(f"pinning the bake's apt at {pin}")
    for name in run(*ssh, "ls /etc/apt/sources.list.d", capture=True).split():
        if name.endswith(".sources"):
            path = f"/etc/apt/sources.list.d/{name}"
            shipped = run(*ssh, f"cat {path}", capture=True)
            run(*ssh, f"sudo sh -ec 'mkdir -p {SHIPPED_SOURCES}; mv {path} {SHIPPED_SOURCES}/; cat > {path}'",
                input=snapshot.pinned(shipped, pin))


def _wait_for(ssh: list[str], container: str, timeout: int = 1800) -> None:
    deadline = time.monotonic() + timeout
    while subprocess.run([*ssh, "true"], capture_output=True, check=False).returncode:
        running = subprocess.run(["docker", "inspect", "--format", "{{.State.Running}}", container],
                                 capture_output=True, text=True, check=False).stdout.strip()
        if running != "true":
            raise BootstrapError(f"the bake's VM stopped: `docker logs {container}`")
        if time.monotonic() > deadline:
            raise BootstrapError(f"no SSH to the bake in {timeout}s: `docker logs {container}`")
        time.sleep(5)


def lay_out(images: Path, image: Image, out: Path, version: str) -> None:
    """The image-based image, at a version, over its bake, unsigned but for what it enrolls and trusts: one
    certificate, as a release's, since the kernel checks verity's signatures against db."""
    say(f"building {image.name} over its bake, at {version}")
    _release(images.parent, image, out, version)
    keys = ["--verity-certificate", "/out/keys/db.crt", "--sign-expected-pcr-certificate", "/out/keys/db.crt",
            "--extra-tree", "/out/keys/auto:/efi/loader/keys/auto"]
    if url := os.environ.get("IMAGES_UPDATE_URL"):
        keys += ["--environment", f"IMAGES_UPDATE_URL={url}"]
    keys += snapshot.sandbox(image.snapshot, image.sandbox_trees, out)
    _clear(f"{image.name}_{version}")
    builder.mkosi(images, *image.args, "--image-version", version, "--extra-tree", "/out/keys/tree:/",
                  "--extra-tree", "/out/release:/", *keys, "build", mounts={out: "/out"})


def _collect(image: Image, out: Path, version: str) -> None:
    """The image's artifacts under its own name, where a test, a derivation and a release look."""
    built = f"{image.name}_{version}"
    for suffix in (image.format, "packages"):
        if (builder.OUTPUT / f"{built}.{suffix}").exists():
            builder.run_in({builder.CACHE: "/cache"}, "mv", f"/cache/output/{built}.{suffix}",
                           f"/cache/{image.name}/{image.name}.{suffix}")
    _own(out)


def _baseline(root: Path, work: Path, ssh: list[str]) -> None:
    """The baseline as the trees run it, with nothing of NetBox or 1Password loaded."""
    ansible = root / "ansible"
    inventory = work / "inventory.yml"
    inventory.write_text(yaml.safe_dump({"all": {"children": {"images": {"hosts": {"bake": {
        "ansible_user": "debian", "ansible_ssh_private_key_file": ssh[2],
        "ansible_ssh_common_args": " ".join(f"'{a}'" if " " in a else a for a in ssh[3:-1]),
        # Its key is this boot's, which the seal removes; Mitogen checks it itself, whatever ssh is told
        "ansible_host_key_checking": False,
    }}}}}}))
    env = os.environ | {
        "ANSIBLE_ROLES_PATH": str(ansible / "roles"),
        "ANSIBLE_COLLECTIONS_PATH": f"{ansible / 'collections'}:{Path.home() / '.ansible/collections'}",
        "ANSIBLE_PIPELINING": "true",
        "ANSIBLE_INTERPRETER_PYTHON": "auto_silent",
        # One interpreter on the guest for the whole run: an emulated one spends most of a task starting Python
        "ANSIBLE_STRATEGY_PLUGINS": str(Path(ansible_mitogen.__file__).parent / "plugins" / "strategy"),
        "ANSIBLE_STRATEGY": "mitogen_linear",
    }
    subprocess.run(["ansible-playbook", "-i", str(inventory), "-i", str(ansible / "baseline"),
                    str(ansible / "baseline.yml")], cwd=work, env=env, check=True)


def _release(root: Path, image: Image, out: Path, version: str) -> None:
    """What this image is, in os-release's format, for whatever re-asserts or derives from it, the
    extensions built for it, each a sysupdate component, and the private CA's roots."""
    git = ["git", "-C", str(root)]
    commit = run(*git, "rev-parse", "HEAD", capture=True).strip()
    dirty = run(*git, "status", "--porcelain", capture=True)
    collections = root / "ansible" / "collections" / "ansible_collections" / "homelab"
    tree = out / "release"
    shutil.rmtree(tree, ignore_errors=True)
    release = tree / "usr" / "lib" / "homelab" / "image-release"
    release.parent.mkdir(parents=True, exist_ok=True)
    if image.image_based:
        for name, entry in catalog.extensions(root / "images").items():
            if image.name in entry["images"]:
                (tree / "usr" / "lib" / f"sysupdate.{name}.component").write_text(COMPONENT.format(name=name))
                (tree / "usr" / "lib" / f"sysupdate.{name}.d").mkdir()
                (tree / "usr" / "lib" / f"sysupdate.{name}.d" / f"{name}.transfer").write_text(
                    TRANSFER.format(name=name, family=image.profiles[0]))
        # A distribution's place for its own, since /usr/local's are Ansible's to add and remove
        trusted = tree / "usr" / "share" / "ca-certificates"
        trusted.mkdir(parents=True)
        for certificate in sorted((root / "pki").glob("root-?.crt")):
            shutil.copy(certificate, trusted / f"homelab-{certificate.name}")
    release.write_text("".join(f"{key}={value}\n" for key, value in {
        "IMAGE_ID": image.name,
        "IMAGE_VERSION": version,
        # Its first profile, which the baseline groups its hosts by
        "HOMELAB_FAMILY": image.profiles[0],
        "BUILD_ID": commit + ("-dirty" if dirty else ""),
        **{f"HOMELAB_{c.name.upper()}_VERSION": yaml.safe_load((c / "galaxy.yml").read_text())["version"]
           for c in sorted(collections.iterdir())},
    }.items()))


def _fingerprint(root: Path, *paths: str) -> str:
    """Every file's path and content under the paths, hashed, as they are in the working tree."""
    digest = hashlib.sha256()
    for path in map(root.joinpath, paths):
        for f in sorted(p for p in path.rglob("*") if p.is_file()) if path.is_dir() else [path]:
            digest.update(str(f.relative_to(root)).encode() + b"\0" + f.read_bytes() + b"\0")
    return digest.hexdigest()


# mkosi's -f would remove its tools tree with them, which a build reuses
def _clear(output: str) -> None:
    builder.run_in({builder.OUTPUT: "/output"}, "find", "/output", "-maxdepth", "1", "-name", f"{output}*",
                   "-exec", "rm", "-rf", "{}", "+")


# The builder runs as root, so what it leaves is handed back
def _own(out: Path) -> None:
    if out.exists():
        builder.run_in({out: "/out"}, "find", "/out", "-maxdepth", "1", "-type", "f",
                       "-exec", "chown", f"{os.getuid()}:{os.getgid()}", "{}", "+")
