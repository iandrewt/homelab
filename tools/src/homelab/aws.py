"""AWS's CLI for the roles account access manager hands out, until AWS's own does it: one `aws sso
login` serves them all through AAM's runtime API, as each profile's credential_process, which is
aws_credentials.py, copied out of the repository.

The sso-session names its account access portal (`account_access_url`) and asks for
`account_access:read_only` and `account_access:assume` beside `sso:account:access`.
"""

import os
import re
import sys
from pathlib import Path

import yaml
from botocore.exceptions import BotoCoreError, ClientError
from botocore.session import Session

from . import aws_credentials
from .aws_credentials import CredentialsError, Portal, write_private
from .repo import Repo

SSO_SESSION = "homelab"
CONFIG = Path(os.environ.get("AWS_CONFIG_FILE", Path.home() / ".aws" / "config"))
INSTALLED = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local" / "share")) / "homelab" / "aws-credentials.py"
# Bootstrap: each member's OrganizationAccountAccessRole, from management, which is break-glass and mailed
MANAGEMENT = "homelab-management"
BOOTSTRAP = "OrganizationAccountAccessRole"

# What each layer names, by the role it reaches: a plan profile per account, a state profile per team,
# what an activation runs as, and an elevation.
# Any other, a team's own, is homelab-<account>-<role>
PROFILE_NAMES = {
    r"org/TofuPlan": "homelab-{account}-plan",
    r"org/Activate": "homelab-{account}-activate",
    r"org/Operator": "homelab-{account}-operator",
    r"tofu-state/tofu-state-(?P<team>[a-z-]+)": "homelab-state-{team}",
    r"(?:.*/)?(?P<role>[^/]+)": "homelab-{account}-{role}",
}


def register(subparsers) -> None:
    aws = subparsers.add_parser("aws", help="profiles for account access manager's roles", description=__doc__)
    actions = aws.add_subparsers(dest="action", required=True, title="actions")

    profiles = actions.add_parser(
        "profiles",
        help="write a profile for every role you're entitled to",
        description="Named as the layers name them. Replaces the sections it writes, and removes those it "
        "wrote for a role no longer handed out, so the rest of the config, management's included, is left as "
        f"it is. Each fetches its credentials through {INSTALLED}, copied here. Each catalogue account the "
        f"organisation holds gets its bootstrap profile too, homelab-<account>-apply, read as {MANAGEMENT}: "
        "a new account's, once org has made it, before anything there can hand you a role.",
    )
    profiles.add_argument("--sso-session", default=SSO_SESSION)
    profiles.add_argument("--dry-run", action="store_true", help="print the sections instead")
    profiles.set_defaults(run=_profiles)


def _profiles(args) -> int:
    try:
        portal = Portal(args.sso_session)
        names = account_slugs(Repo.discover())
        roles = portal.roles()
    except CredentialsError as failure:
        print(failure, file=sys.stderr)
        return 1
    sections = profile_sections(roles, names, args.sso_session, _command(INSTALLED)) | bootstrap_sections(names)
    if args.dry_run:
        print("".join(sections.values()), end="")
        return 0
    write_private(INSTALLED, Path(aws_credentials.__file__).read_text())
    CONFIG.write_text(replace_sections(CONFIG.read_text(), sections, args.sso_session))
    print(f"wrote {len(sections)} profiles to {CONFIG}", file=sys.stderr)
    return 0


def account_slugs(repo: Repo) -> dict[str, str]:
    accounts = repo.root / "tofu" / "platform" / "aws" / "accounts"
    return {yaml.safe_load(f.read_text())["name"]: f.stem for f in sorted(accounts.glob("*.yaml"))}


def profile_name(role: dict, slugs: dict[str, str]) -> str:
    path = role["roleArn"].split(":role/", 1)[1]
    match, name = next((m, n) for p, n in PROFILE_NAMES.items() if (m := re.fullmatch(p, path)))
    return name.format(account=slugs.get(role["accountName"], role["accountId"]), **match.groupdict())


def profile_sections(roles: list[dict], slugs: dict[str, str], sso_session: str, command: str) -> dict[str, str]:
    sections = {}
    for role in sorted(roles, key=lambda r: r["roleArn"]):
        name = profile_name(role, slugs)
        command_line = f"{command} {role['roleArn']} --session-name {name} --sso-session {sso_session}"
        sections[name] = f"[profile {name}]\ncredential_process = {command_line}\nregion = ap-southeast-2\n\n"
    return sections


def bootstrap_sections(slugs: dict[str, str]) -> dict[str, str]:
    try:
        pages = Session(profile=MANAGEMENT).create_client("organizations").get_paginator("list_accounts").paginate()
        ids = {account["Name"]: account["Id"] for page in pages for account in page["Accounts"]}
    except (BotoCoreError, ClientError) as failure:
        print(f"no bootstrap profiles: {failure}", file=sys.stderr)
        return {}
    return {
        f"homelab-{slug}-apply": f"[profile homelab-{slug}-apply]\nrole_arn = arn:aws:iam::{ids[name]}:role/{BOOTSTRAP}\n"
        f"source_profile = {MANAGEMENT}\nregion = ap-southeast-2\n\n"
        for name, slug in slugs.items() if name in ids
    }


def replace_sections(config: str, sections: dict[str, str], sso_session: str) -> str:
    """Swaps each named profile's section for its new one, drops one it wrote for a role no longer handed
    out, and appends the rest; anything else is kept."""
    ours = re.compile(
        rf"(?m)^credential_process = .+ --session-name \S+ --sso-session {re.escape(sso_session)}$"
    )
    blocks = re.split(r"(?m)^(?=\[)", config)
    kept, written = [], set()
    for block in blocks:
        header = re.match(r"\[profile ([^\]]+)\]", block)
        if header and header[1] in sections:
            kept.append(sections[header[1]])
            written.add(header[1])
        elif not (header and ours.search(block)):
            kept.append(block)
    text = "".join(kept)
    rest = [section for name, section in sections.items() if name not in written]
    if rest and not text.endswith("\n\n"):
        text = text.rstrip("\n") + "\n\n"
    return (text + "".join(rest)).rstrip("\n") + "\n"


def _command(script: Path) -> str:
    # The interpreter itself, never the venv's: -I keeps out the environment, the working directory and
    # user site-packages
    return f"{Path(sys.executable).resolve()} -I {script}"
