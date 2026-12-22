"""Pinning what a host is, once it's trusted: its SSH host key, made on the host and recorded in
NetBox from a fingerprint checked some other way, which every later connection is then held to.

It writes, so it runs as you: point NETBOX_ITEM_REF at your own token, and the changelog says
who trusted what.
"""

import base64
import hashlib
import ipaddress
import subprocess
import sys
from pathlib import Path

from pynetbox import RequestError

from . import netbox

KNOWN_HOSTS = Path.home() / ".ssh" / "known_hosts"


class PinError(Exception):
    pass


def register(subparsers) -> None:
    pin = subparsers.add_parser("pin", help="record a host's identity in NetBox", description=__doc__)
    targets = pin.add_subparsers(dest="target", required=True, title="targets")

    ssh = targets.add_parser(
        "ssh", help="a host's Ed25519 host key, which Ansible connects by",
        description="Scanned at whichever of its primary addresses answer, and recorded if it's the key your own "
        "known_hosts already holds for it, or has the fingerprint you read from its console "
        "(`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`).",
    )
    ssh.add_argument("host")
    ssh.add_argument("--site", help="its site's slug, where the name is at more than one")
    ssh.add_argument("--fingerprint", help="SHA256:..., as its console shows it")
    ssh.set_defaults(run=_ssh)


def _ssh(args) -> int:
    try:
        nb = netbox.api()
        host = _host(nb, args.host, args.site)
        addresses = [str(ipaddress.ip_interface(p.address).ip) for p in (host.primary_ip6, host.primary_ip4) if p]
        if not addresses:
            raise PinError(f"{args.host} has no primary address to scan")
        # A node being installed has only the address its installer gave it
        scanned = {a: _scan(a) for a in addresses}
        silent = [a for a, k in scanned.items() if k is None]
        keys = {k for k in scanned.values() if k is not None}
        if not keys:
            raise PinError(f"no Ed25519 host key at {', '.join(addresses)}")
        if len(keys) != 1:
            raise PinError(f"{args.host} answers with different keys at {', '.join(a for a in addresses if a not in silent)}")
        if silent:
            print(f"{', '.join(silent)} didn't answer: pinned from the rest", file=sys.stderr)
        key = keys.pop()
        names = [p.dns_name for p in (host.primary_ip6, host.primary_ip4) if p and p.dns_name]
        _trust(key, args.fingerprint, addresses + names)
        host.update({"custom_fields": {"ssh_host_key": key}})
    except (netbox.Unreachable, PinError) as bad:
        print(f"FAIL: {bad}", file=sys.stderr)
        return 1
    except RequestError as refused:
        print(f"FAIL: NetBox: {refused}. Pin as yourself: NETBOX_ITEM_REF=op://<vault>/<your token>",
              file=sys.stderr)
        return 1
    print(f"pinned {args.host}: {_fingerprint(key)}")
    return 0


def _host(nb, name: str, site: str | None):
    filters = {"name": name, **({"site": site} if site else {})}
    found = [*nb.dcim.devices.filter(**filters), *nb.virtualization.virtual_machines.filter(**filters)]
    if len(found) != 1:
        where = ", ".join(sorted(str(h.site and h.site.slug) for h in found)) or "no site"
        raise PinError(f"{len(found)} hosts are named {name} ({where}): name its site with --site")
    return found[0]


def _scan(address: str) -> str | None:
    scanned = subprocess.run(["ssh-keyscan", "-T", "5", "-t", "ed25519", address],
                             capture_output=True, text=True, check=False).stdout
    # OpenSSH 10 prints its `# host:port banner` comment here too, not only to stderr
    keys = [line.split()[1:3] for line in scanned.splitlines() if line.split()[1:2] == ["ssh-ed25519"]]
    return " ".join(keys[0]) if len(keys) == 1 else None


def _fingerprint(key: str) -> str:
    digest = hashlib.sha256(base64.b64decode(key.split()[1])).digest()
    return "SHA256:" + base64.b64encode(digest).decode().rstrip("=")


def _trust(key: str, fingerprint: str | None, names: list[str]) -> None:
    """The key, if it's the one checked some other way: given by fingerprint, or already in
    your known_hosts under one of its names. A different key held there is never overridden."""
    if fingerprint is not None:
        if fingerprint != _fingerprint(key):
            raise PinError(f"it answers with {_fingerprint(key)}, not {fingerprint}")
        return
    held = set()
    for name in names:
        found = subprocess.run(["ssh-keygen", "-F", name, "-f", str(KNOWN_HOSTS)],
                               capture_output=True, text=True, check=False).stdout
        held |= {" ".join(line.split()[1:3]) for line in found.splitlines()
                 if not line.startswith("#") and line.split()[1:2] == ["ssh-ed25519"]}
    if key in held:
        return
    if held:
        raise PinError(f"your known_hosts holds another Ed25519 key for it than the {_fingerprint(key)} "
                       "it answers with. If it was rebuilt, check its console and pass --fingerprint")
    raise PinError(f"it answers with {_fingerprint(key)}, which your known_hosts doesn't hold. Check it "
                   "against its console, then pass --fingerprint")
