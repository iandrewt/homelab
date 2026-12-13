"""A release's tag, as the signing job sends it (`git cat-file tag`): its signature by your key, checked by gpgv
against a keyring holding yours alone, says which commit and which name you released. So the executor needs no
git, and GitHub's word for neither."""

import re
import subprocess
import tempfile
from pathlib import Path

SIGNATURE = "-----BEGIN PGP SIGNATURE-----"


class Refused(Exception):
    pass


def check(raw: bytes, ref: str, commit: str, keyring: Path) -> str:
    """The signing key's fingerprint, once the tag is yours and names ref and commit."""
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as failure:
        raise Refused("not a tag object") from failure
    at = text.find(SIGNATURE)
    if at < 0 or text.count(SIGNATURE) != 1:
        raise Refused("not signed")
    signed, signature = text[:at], text[at:]
    header, _, _ = signed.partition("\n\n")
    fields = dict(line.split(" ", 1) for line in header.splitlines() if " " in line)
    if not re.fullmatch(r"object [0-9a-f]{40}\ntype commit\ntag .+\ntagger .+", header):
        raise Refused("not an annotated tag of a commit")
    if fields["object"] != commit:
        raise Refused(f"names {fields['object'][:12]}, not the run's {commit[:12]}")
    if f"refs/tags/{fields['tag']}" != ref:
        raise Refused(f"is {fields['tag']}, not {ref}")
    with tempfile.TemporaryDirectory() as work:
        (Path(work) / "tag").write_text(signed)
        (Path(work) / "tag.asc").write_text(signature)
        verified = subprocess.run(["gpgv", "--status-fd", "1", "--keyring", str(keyring), "tag.asc", "tag"],
                                  cwd=work, capture_output=True, text=True, check=False)
    valid = [line.split() for line in verified.stdout.splitlines() if line.startswith("[GNUPG:] VALIDSIG ")]
    if verified.returncode or len(valid) != 1:
        raise Refused(f"not signed by your key: {verified.stderr.strip()}")
    return valid[0][2]
