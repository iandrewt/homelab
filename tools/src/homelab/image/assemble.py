"""An image-based image, signed in rounds, since each signature covers the last: mkosi leaves it unsigned, with
its verity signature partition empty and its UKI's PCR policies unsigned, and each round joins what the key
signed and asks for what that makes. The UKI's Secure Boot signature covers its PCR signatures, so it's a round
of its own; a channel's sums are the last, once the image is whole and tested."""

import base64
import hashlib
import json
from pathlib import Path

from ..bootstrap.shell import say
from . import builder, signing
from .images import Image

EFI = {"x86-64": "x64", "arm64": "aa64"}
ESP = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
# The builder runs as root, and each round's files are read and written here between its steps
OWN = f"\nchown -R {signing.USER} /out/signing\n"

# mkosi's output, moved where every round finds it: $1 the output's name, $2 the EFI architecture
PREPARE = """
set -eu
built=$1
cd /out/signing
mkdir disk
mv /cache/output/"$built".raw disk/disk.raw
mv /cache/output/"$built".usr-*.raw disk/
mv /cache/output/"$built".efi uki.efi
mv /cache/output/"$built".pcrs pcrs.json
mv /cache/output/"$built".roothash roothash
mcopy -n -i /cache/output/"$built".esp.raw ::/EFI/systemd/systemd-boot$2.efi boot.efi
rm -f /cache/output/"$built".esp.raw /cache/output/"$built".qcow2
"""

# What the tools tree's systemd does, as no release of the builder's can: the root hash's, the policies' and
# systemd-boot's signatures joined, and what the UKI's Secure Boot signature signs
FIRST = """
set -eu
cd /out/signing
ukify build --join-pcrsig=uki.efi --pcrsig=@pcrsig.json --output uki.pcrsig.efi
mv uki.pcrsig.efi uki.efi
/usr/lib/systemd/systemd-sbsign sign --certificate=/out/keys/db.crt --signed-data=boot.data \\
  --signed-data-signature=boot.sig --output=boot.signed.efi boot.efi
mv boot.signed.efi boot.efi
/usr/lib/systemd/systemd-keyutil pkcs7 --certificate=/out/keys/db.crt --signature=verity.sig --output=verity.p7s
/usr/lib/systemd/systemd-sbsign sign --certificate=/out/keys/db.crt --prepare-offline-signing --output=uki.data uki.efi
"""
SECOND = """
set -eu
cd /out/signing
/usr/lib/systemd/systemd-sbsign sign --certificate=/out/keys/db.crt --signed-data=uki.data \\
  --signed-data-signature=uki.sig --output=uki.signed.efi uki.efi
mv uki.signed.efi uki.efi
systemd-repart --dry-run=no --no-pager --offline=yes --sector-size=512 --architecture={architecture} \\
  --root=/out/signing/root --definitions=/cache/project/mkosi.profiles/ymir/mkosi.repart \\
  --certificate=/out/keys/db.crt --join-signature="$(cat roothash):verity.p7s" disk/disk.raw
"""
# The joined disk's verity signature as its own file, as sysupdate takes it and mkosi splits the others, and its
# ESP's signed files: $1 the output's name, $2 the EFI architecture, $3 the ESP's offset, $4 the signature's file,
# $5 its partition's offset and size, in sectors
FINISH = """
set -eu
cd /out/signing
efi=$2
dd if=disk/disk.raw of="disk/$4" bs=512 skip="${5%:*}" count="${5#*:}" status=none
esp="disk/disk.raw@@$3"
mcopy -o -i "$esp" boot.efi ::/EFI/systemd/systemd-boot$efi.efi
mcopy -o -i "$esp" boot.efi ::/EFI/BOOT/BOOT$(echo $efi | tr a-z A-Z).EFI
mcopy -o -i "$esp" uki.efi ::/EFI/Linux/"$1".efi
"""


def prepare(images: Path, image: Image, out: Path, version: str) -> None:
    """mkosi's unsigned output, and the first round's request: the root hash, each PCR policy, and
    systemd-boot."""
    built = f"{image.name}_{version}"
    work = out / signing.WORK
    builder.run_in({out: "/out"}, "rm", "-rf", f"/out/{signing.WORK}")
    work.mkdir()
    builder.run_in({out: "/out", builder.CACHE: "/cache"}, "sh", "-c", PREPARE + OWN, "sh", built,
                   EFI[image.architecture])
    _box(images, out, "/usr/lib/systemd/systemd-sbsign sign --certificate=/out/keys/db.crt --prepare-offline-signing"
         " --output=/out/signing/boot.data /out/signing/boot.efi")
    # What the signature partition's label is expanded from
    (work / "root" / "usr" / "lib").mkdir(parents=True)
    (work / "root" / "usr" / "lib" / "os-release").write_text(f"IMAGE_ID={image.name}\nIMAGE_VERSION={version}\n")
    (work / "state.json").write_text(json.dumps({"image": image.name, "version": version, "round": 1}) + "\n")
    signing.request(out, 1, {
        "verity": hashlib.sha256((work / "roothash").read_text().strip().encode()).digest(),
        **{f"pcr-{i}": hashlib.sha256(bytes.fromhex(policy["tbs"])).digest()
           for i, policy in enumerate(_policies(work))},
        "boot": hashlib.sha256((work / "boot.data").read_bytes()).digest(),
    })


def assemble(images: Path, image: Image, out: Path, into: str = "updates") -> str | None:
    """Joins the last round's signatures, and asks for the next's; once the image is whole, returns its
    version, its disk in mkosi's output and what sysupdate takes in `into`, their sums unsigned."""
    work = out / signing.WORK
    state = json.loads((work / "state.json").read_text())
    number = state["round"]
    signed = signing.signatures(out, number)
    if number == 1:
        policies = _policies(work)
        for i, policy in enumerate(policies):
            policy["sig"] = base64.b64encode(signed[f"pcr-{i}"]).decode()
        (work / "pcrsig.json").write_text(json.dumps({"sha256": policies}))
        (work / "verity.sig").write_bytes(signed["verity"])
        (work / "boot.sig").write_bytes(signed["boot"])
        _box(images, out, FIRST)
        signing.request(out, 2, {"uki": hashlib.sha256((work / "uki.data").read_bytes()).digest()})
        state["round"] = 2
        (work / "state.json").write_text(json.dumps(state) + "\n")
        return None
    (work / "uki.sig").write_bytes(signed["uki"])
    _box(images, out, SECOND.format(architecture=image.architecture))
    _finish(image, out, state["version"], into)
    return state["version"]


# An extension's output, moved where its round finds it: $1 its name
EXTENSION = """
set -eu
cd /out/signing
mv /cache/output/"$1".raw extension.raw
mv /cache/output/"$1".roothash roothash
mv /cache/output/"$1".repart.d definitions
"""
# Its verity signature joined, by the definitions mkosi built it from
JOIN_EXTENSION = """
set -eu
cd /out/signing
/usr/lib/systemd/systemd-keyutil pkcs7 --certificate=/out/keys/db.crt --signature=verity.sig --output=verity.p7s
mkdir -p empty
systemd-repart --dry-run=no --no-pager --offline=yes --architecture={architecture} --root=/out/signing/empty \\
  --definitions=/out/signing/definitions --certificate=/out/keys/db.crt \\
  --join-signature="$(cat roothash):verity.p7s" extension.raw
"""


def prepare_extension(out: Path, name: str) -> None:
    """An extension's unsigned output, and its one round's request: its root hash."""
    work = out / signing.WORK
    builder.run_in({out: "/out"}, "rm", "-rf", f"/out/{signing.WORK}")
    work.mkdir()
    builder.run_in({out: "/out", builder.CACHE: "/cache"}, "sh", "-c", EXTENSION + OWN, "sh", name)
    (work / "state.json").write_text(json.dumps({"extension": name, "round": 1}) + "\n")
    signing.request(out, 1, {"verity": hashlib.sha256((work / "roothash").read_text().strip().encode()).digest()})


def join_extension(images: Path, image: Image, out: Path) -> Path:
    """The extension with its signature joined."""
    work = out / signing.WORK
    (work / "verity.sig").write_bytes(signing.signatures(out, 1)["verity"])
    _box(images, out, JOIN_EXTENSION.format(architecture=image.architecture))
    return work / "extension.raw"


def _finish(image: Image, out: Path, version: str, into: str) -> None:
    built = f"{image.name}_{version}"
    work = out / signing.WORK
    table = json.loads(builder.run_in({out: "/out"}, "sfdisk", "--json", f"/out/{signing.WORK}/disk/disk.raw",
                                      capture=True))["partitiontable"]
    partitions = {p["type"].lower(): p for p in table["partitions"]}
    sig, = (p for p in table["partitions"] if p.get("name", "").endswith("_s"))
    usr, = (f.name.split(".")[-3] for f in (work / "disk").glob(f"{built}.usr-*-verity.*.raw"))
    split = f"{built}.{usr}-sig.{sig['uuid'].replace('-', '').lower()}.raw"
    builder.run_in({out: "/out"}, "sh", "-c", FINISH, "sh", built, EFI[image.architecture],
                   str(partitions[ESP]["start"] * 512), split, f"{sig['start']}:{sig['size']}")
    say(f"signed {built}")
    builder.run_in({out: "/out", builder.CACHE: "/cache"}, "sh", "-ec", f"""
rm -rf /out/{into}
mkdir /out/{into}
cp /out/{signing.WORK}/uki.efi /out/{into}/{built}.efi
cp /out/{signing.WORK}/boot.efi /out/{into}/{built}.systemd-boot
cp /out/{signing.WORK}/disk/{built}.usr-*.raw /out/{into}/
cd /out/{into}
sha256sum -- * > SHA256SUMS
cp --sparse=always /out/{signing.WORK}/disk/disk.raw /cache/output/{built}.raw
""" + (f"qemu-img convert -O qcow2 -c /cache/output/{built}.raw /cache/output/{built}.qcow2\n"
       if image.format == "qcow2" else "") + OWN.replace("signing", f"signing /out/{into}"))


def _policies(work: Path) -> list[dict]:
    return json.loads((work / "pcrs.json").read_text())["sha256"]


def _box(images: Path, out: Path, script: str) -> None:
    # Forced, so a runner with no tools tree builds it
    builder.mkosi(images, "--force", "box", "--", "sh", "-c", script + OWN, mounts={out: "/out"})
