"""A signing job's GitHub OIDC token, verified against GitHub's keys and the release's rules: what it may ask
for is decided here, never by what the request says."""

import re
from dataclasses import dataclass

import jwt

ISSUER = "https://token.actions.githubusercontent.com"
KEYS = f"{ISSUER}/.well-known/jwks"
TAG = re.compile(r"refs/tags/(?P<kind>image|extension)/(?P<subject>[a-z0-9-]{1,64})/(?P<version>[0-9A-Za-z.+~-]{1,64})")
ENVIRONMENTS = {"image-release", "image-promote", "extension-release", "extension-promote"}


class Refused(Exception):
    pass


@dataclass(frozen=True)
class Rules:
    audience: str
    repository: str  # owner/name, as job_workflow_ref names it
    repository_id: str
    actor_id: str
    workflow: str = ".github/workflows/images.yml"


@dataclass(frozen=True)
class Release:
    """What the token says about the run asking, and nothing the request says."""
    jti: str
    ref: str
    kind: str
    subject: str
    version: str
    commit: str
    run: int
    attempt: int
    environment: str


def release(token: str, rules: Rules, keys: jwt.PyJWKClient) -> Release:
    try:
        key = keys.get_signing_key_from_jwt(token)
        claims = jwt.decode(token, key, algorithms=["RS256"], audience=rules.audience, issuer=ISSUER,
                            options={"require": ["exp", "iat", "nbf", "jti", "sub"]})
    except jwt.PyJWTError as failure:
        raise Refused(f"token: {failure}") from failure
    tag = TAG.fullmatch(claims.get("ref", ""))
    workflow = f"{rules.repository}/{rules.workflow}@{claims.get('ref')}"
    wrong = [name for name, ok in (
        ("repository_id", claims.get("repository_id") == rules.repository_id),
        ("actor_id", claims.get("actor_id") == rules.actor_id),
        ("event_name", claims.get("event_name") == "push"),
        ("ref", tag is not None and claims.get("ref_type") == "tag"),
        ("job_workflow_ref", claims.get("job_workflow_ref") == workflow),
        ("workflow_ref", claims.get("workflow_ref") == workflow),
        ("environment", claims.get("environment") in ENVIRONMENTS),
        ("sha", re.fullmatch(r"[0-9a-f]{40}", claims.get("sha", "")) is not None),
        ("run", str(claims.get("run_id", "")).isdigit() and str(claims.get("run_attempt", "")).isdigit()),
    ) if not ok]
    if wrong:
        raise Refused(f"token's {', '.join(wrong)} not a release's")
    if not claims["environment"].startswith(tag["kind"]):
        raise Refused(f"an {tag['kind']} in {claims['environment']}")
    return Release(jti=claims["jti"], ref=claims["ref"], kind=tag["kind"], subject=tag["subject"],
                   version=tag["version"], commit=claims["sha"], run=int(claims["run_id"]),
                   attempt=int(claims["run_attempt"]), environment=claims["environment"])
