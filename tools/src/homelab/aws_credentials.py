"""A role's credentials from account access manager, as an AWS profile's credential_process prints them:
the sso-session's token, refreshed as the AWS CLI refreshes it, exchanged at AAM's runtime API.

`homelab aws profiles` copies this file out of the repository and runs it with `python -I`, so it takes
nothing but the standard library: no dependency, nor anything a sync writes, runs with the token.
"""

import argparse
import configparser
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

AWS = Path.home() / ".aws"
# The CLI refreshes a token this close to its expiry, and so a credential this close to its own
REFRESH = timedelta(minutes=15)


class CredentialsError(Exception):
    pass


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("role_arn")
    parser.add_argument("--session-name", required=True, help="the profile's name, which CloudTrail shows")
    parser.add_argument("--sso-session", required=True)
    args = parser.parse_args(argv)
    try:
        key = hashlib.sha256(f"account-access {args.role_arn} {args.session_name}".encode()).hexdigest()
        cached = AWS / "cli" / "cache" / f"{key}.json"
        credentials = _fresh(cached)
        if credentials is None:
            credentials = Portal(args.sso_session).credentials(args.role_arn, args.session_name)
            write_private(cached, json.dumps(credentials))
    except CredentialsError as failure:
        print(failure, file=sys.stderr)
        return 1
    print(json.dumps(credentials))
    return 0


class Portal:
    def __init__(self, sso_session: str):
        config = configparser.ConfigParser(interpolation=None, strict=False)
        config.read(os.environ.get("AWS_CONFIG_FILE", AWS / "config"))
        if not config.has_section(f"sso-session {sso_session}"):
            raise CredentialsError(f"no sso-session {sso_session} in the AWS config")
        session = config[f"sso-session {sso_session}"]
        match = re.match(r"https://(aa-[a-z0-9]+)\.account-access\.", session.get("account_access_url", ""))
        if not match:
            raise CredentialsError(f"sso-session {sso_session} has no account_access_url")
        self.tenant = match[1]
        self.base = f"https://account-access-runtime.{session['sso_region']}.api.aws"
        self.token = token(sso_session, session["sso_region"])

    def roles(self) -> list[dict]:
        roles, page_token = [], None
        while True:
            page = self._get("/access", tenantId=self.tenant, **({"nextToken": page_token} if page_token else {}))
            roles += page["roles"]
            if not (page_token := page.get("nextToken")):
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
        request = urllib.request.Request(
            f"{self.base}{path}?{urllib.parse.urlencode(params)}", headers={"authorization": f"Bearer {self.token}"}
        )
        return _call(request, "account access manager")


def token(sso_session: str, region: str) -> str:
    """The sso-session's access token from the CLI's cache, refreshed there as botocore would."""
    path = AWS / "sso" / "cache" / f"{hashlib.sha1(sso_session.encode()).hexdigest()}.json"
    login = f"aws sso login --sso-session {sso_session}"
    try:
        cached = json.loads(path.read_text())
        expires = _time(cached["expiresAt"])
    except (OSError, ValueError, KeyError):
        raise CredentialsError(f"no token: {login}") from None
    now = datetime.now(UTC)
    if expires - now > REFRESH:
        return cached["accessToken"]
    try:
        if not cached.get("refreshToken") or _time(cached["registrationExpiresAt"]) <= now:
            raise CredentialsError(f"the token can't be refreshed: {login}")
        refreshed = _call(urllib.request.Request(
            f"https://oidc.{region}.amazonaws.com/token", method="POST", headers={"content-type": "application/json"},
            data=json.dumps({"clientId": cached["clientId"], "clientSecret": cached["clientSecret"],
                             "grantType": "refresh_token", "refreshToken": cached["refreshToken"]}).encode(),
        ), "SSO OIDC")
    except (CredentialsError, KeyError, ValueError) as failure:
        if expires > now:
            return cached["accessToken"]
        raise CredentialsError(f"{failure}: {login}") from None
    cached.update(
        accessToken=refreshed["accessToken"],
        expiresAt=(now + timedelta(seconds=refreshed["expiresIn"])).strftime("%Y-%m-%dT%H:%M:%SZ"),
        refreshToken=refreshed.get("refreshToken", cached["refreshToken"]),
    )
    write_private(path, json.dumps(cached))
    return cached["accessToken"]


def write_private(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(dir=path.parent, suffix=".tmp")
    with os.fdopen(descriptor, "w") as file:
        file.write(text)
    os.replace(temporary, path)


def _call(request: urllib.request.Request, service: str) -> dict:
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)
    except urllib.error.HTTPError as failure:
        raise CredentialsError(f"{service}: {failure.code} {failure.read().decode()[:300]}") from None
    except urllib.error.URLError as failure:
        raise CredentialsError(f"{service}: {failure.reason}") from None


def _fresh(path: Path) -> dict | None:
    try:
        credentials = json.loads(path.read_text())
        expires = _time(credentials["Expiration"])
    except (OSError, ValueError, KeyError):
        return None
    return credentials if expires - datetime.now(UTC) > REFRESH else None


def _time(text: str) -> datetime:
    return datetime.fromisoformat(text)


if __name__ == "__main__":
    sys.exit(main())
