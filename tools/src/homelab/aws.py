"""AWS's CLI for the roles account access manager hands out, until AWS's own does it: one `aws sso
login` serves them all through AAM's runtime API, as each profile's credential_process.

The sso-session names its account access portal (`account_access_url`) and asks for
`account_access:read_only` and `account_access:assume` beside `sso:account:access`.
"""

import hashlib
import json
import os
import re
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from datetime import UTC, datetime, timedelta
from pathlib import Path

import yaml
from botocore.exceptions import BotoCoreError
from botocore.session import Session
from botocore.tokens import SSOTokenProvider

from .repo import Repo

SSO_SESSION = "homelab"
CONFIG = Path(os.environ.get("AWS_CONFIG_FILE", Path.home() / ".aws" / "config"))
CACHE = Path.home() / ".aws" / "cli" / "cache"

# What each layer names, by the role it reaches: a plan profile per account, a state profile per team,
# and what an activation runs as.
# Any other, a team's own, is homelab-<account>-<role>
PROFILE_NAMES = {
    r"org/TofuPlan": "homelab-{account}-plan",
    r"org/Activate": "homelab-{account}-activate",
    r"tofu-state/tofu-state-(?P<team>[a-z-]+)": "homelab-state-{team}",
    r"(?:.*/)?(?P<role>[^/]+)": "homelab-{account}-{role}",
}


class AwsError(Exception):
    pass


def register(subparsers) -> None:
    aws = subparsers.add_parser("aws", help="profiles for account access manager's roles", description=__doc__)
    actions = aws.add_subparsers(dest="action", required=True, title="actions")

    profiles = actions.add_parser(
        "profiles",
        help="write a profile for every role you're entitled to",
        description="Named as the layers name them. Replaces the sections it writes, and removes those it "
        "wrote for a role no longer handed out, so the rest of the config, management's and bootstrap's "
        "included, is left as it is.",
    )
    profiles.add_argument("--sso-session", default=SSO_SESSION)
    profiles.add_argument("--dry-run", action="store_true", help="print the sections instead")
    profiles.set_defaults(run=_profiles)

    credentials = actions.add_parser(
        "credentials", help="a role's credentials, as credential_process prints them"
    )
    credentials.add_argument("role_arn")
    credentials.add_argument("--session-name", required=True, help="the profile's name, which CloudTrail shows")
    credentials.add_argument("--sso-session", default=SSO_SESSION)
    credentials.set_defaults(run=_credentials)


def _profiles(args) -> int:
    try:
        portal = Portal(args.sso_session)
        names = account_slugs(Repo.discover())
        sections = profile_sections(portal.roles(), names, args.sso_session, _executable())
    except AwsError as failure:
        print(failure, file=sys.stderr)
        return 1
    if args.dry_run:
        print("".join(sections.values()), end="")
        return 0
    CONFIG.write_text(replace_sections(CONFIG.read_text(), sections, args.sso_session))
    print(f"wrote {len(sections)} profiles to {CONFIG}", file=sys.stderr)
    return 0


def _credentials(args) -> int:
    try:
        cached = _cache_path(args.role_arn, args.session_name)
        credentials = _fresh(cached)
        if credentials is None:
            credentials = Portal(args.sso_session).credentials(args.role_arn, args.session_name)
            _write_private(cached, json.dumps(credentials))
    except AwsError as failure:
        print(failure, file=sys.stderr)
        return 1
    print(json.dumps(credentials))
    return 0


class Portal:
    def __init__(self, sso_session: str):
        config = Session().full_config.get("sso_sessions", {}).get(sso_session)
        if not config:
            raise AwsError(f"no sso-session {sso_session} in {CONFIG}")
        match = re.match(r"https://(aa-[a-z0-9]+)\.account-access\.", config.get("account_access_url", ""))
        if not match:
            raise AwsError(f"sso-session {sso_session} has no account_access_url")
        self.tenant = match[1]
        self.base = f"https://account-access-runtime.{config['sso_region']}.api.aws"
        self.sso_session = sso_session
        self.token = _TokenProvider(sso_session, config).load_token()

    def roles(self) -> list[dict]:
        roles, token = [], None
        while True:
            page = self._get("/access", tenantId=self.tenant, **({"nextToken": token} if token else {}))
            roles += page["roles"]
            if not (token := page.get("nextToken")):
                return roles

    def credentials(self, role_arn: str, session_name: str) -> dict:
        # Each lasts the role's MaxSessionDuration at most, an hour for every role it hands out
        issued = self._get(
            "/access/credentials", tenantId=self.tenant, roleArn=role_arn, accessType="PROGRAMMATIC_ACCESS",
            sessionName=session_name, sessionDuration=3600,
        )["credentialsDetails"]["programmaticAccess"]
        return {
            "Version": 1,
            "AccessKeyId": issued["accessKeyId"],
            "SecretAccessKey": issued["secretAccessKey"],
            "SessionToken": issued["sessionToken"],
            "Expiration": issued["expiration"],
        }

    def _get(self, path: str, **params) -> dict:
        try:
            token = self.token.get_frozen_token().token
        except BotoCoreError as failure:
            raise AwsError(f"{failure}: aws sso login --sso-session {self.sso_session}") from None
        request = urllib.request.Request(
            f"{self.base}{path}?{urllib.parse.urlencode(params)}", headers={"authorization": f"Bearer {token}"}
        )
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.load(response)
        except urllib.error.HTTPError as failure:
            raise AwsError(f"account access manager: {failure.code} {failure.read().decode()[:300]}") from None


# botocore's provider finds its sso-session through a profile; this one is told it
class _TokenProvider(SSOTokenProvider):
    def __init__(self, name: str, config: dict):
        self._name, self._config = name, config
        super().__init__(Session())

    def _load_sso_config(self):
        return {"session_name": self._name, "sso_region": self._config["sso_region"],
                "sso_start_url": self._config["sso_start_url"]}


def account_slugs(repo: Repo) -> dict[str, str]:
    accounts = repo.root / "tofu" / "platform" / "aws" / "accounts"
    return {yaml.safe_load(f.read_text())["name"]: f.stem for f in sorted(accounts.glob("*.yaml"))}


def profile_name(role: dict, slugs: dict[str, str]) -> str:
    path = role["roleArn"].split(":role/", 1)[1]
    match, name = next((m, n) for p, n in PROFILE_NAMES.items() if (m := re.fullmatch(p, path)))
    return name.format(account=slugs.get(role["accountName"], role["accountId"]), **match.groupdict())


def profile_sections(roles: list[dict], slugs: dict[str, str], sso_session: str, executable: str) -> dict[str, str]:
    sections = {}
    for role in sorted(roles, key=lambda r: r["roleArn"]):
        name = profile_name(role, slugs)
        command = f"{executable} aws credentials {role['roleArn']} --session-name {name} --sso-session {sso_session}"
        sections[name] = f"[profile {name}]\ncredential_process = {command}\nregion = ap-southeast-2\n\n"
    return sections


def replace_sections(config: str, sections: dict[str, str], sso_session: str) -> str:
    """Swaps each named profile's section for its new one, drops one it wrote for a role no longer handed
    out, and appends the rest; anything else is kept."""
    ours = re.compile(
        rf"(?m)^credential_process = \S+ aws credentials \S+ --session-name \S+ --sso-session {re.escape(sso_session)}$"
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


def _executable() -> str:
    # The venv's entry point, so credential_process runs from any directory without uv
    return str(Path(sys.argv[0]).resolve())


def _cache_path(role_arn: str, session_name: str) -> Path:
    key = hashlib.sha256(f"account-access {role_arn} {session_name}".encode()).hexdigest()
    return CACHE / f"{key}.json"


def _fresh(path: Path) -> dict | None:
    try:
        credentials = json.loads(path.read_text())
        expires = datetime.fromisoformat(credentials["Expiration"].replace("Z", "+00:00"))
    except (OSError, ValueError, KeyError):
        return None
    return credentials if expires - datetime.now(UTC) > timedelta(minutes=15) else None


def _write_private(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(dir=path.parent, suffix=".tmp")
    with os.fdopen(descriptor, "w") as file:
        file.write(text)
    os.replace(temporary, path)
