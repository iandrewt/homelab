"""Activates an org-tier apply once you've read its plans: each rendered here, by your own tofu at the
run's commit, from the plans artifact the apply job takes, never from what the run printed. OrgTofuApply
in each account they change is then tagged with the run, its attempt and the artifact's digest, which
the apply job refuses to differ from its own, as Activate, or as ManagementAdministrator in management.

Or a release, once its tag is checked here: signed by your own signing key, naming the run's commit, on
main. images-release is then tagged with the run and its attempt, as bootstrap.

The run is read with a GitHub token from 1Password (GITHUB_TOKEN_REF) that can read Actions.
"""

import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

from botocore.exceptions import BotoCoreError, ClientError
from botocore.session import Session

from . import secrets
from .repo import Repo

TOKEN_REF = "op://Personal/GitHub Personal Access Token/token"
TOFU = ".github/workflows/tofu.yml"
IMAGES = ".github/workflows/images.yml"
API = "https://api.github.com"
PLAN = re.compile(r"tofu/(?:[a-z0-9-]+/)+tfplan")
RELEASE = re.compile(r"(?:image|extension)/[a-z0-9-]+/[0-9A-Za-z.+~-]+")


class ActivationError(Exception):
    pass


def register(subparsers) -> None:
    activate = subparsers.add_parser("activate", help="read an org-tier run's plans, or check a release's tag, "
                                     "then activate it", description=__doc__)
    activate.add_argument("run_id", metavar="run", type=int,
                          help="the tofu.yml or images.yml run, as its notice names it")
    activate.set_defaults(run=_activate)


def _activate(args) -> int:
    root = Repo.discover().root
    try:
        github = GitHub(_repository(root), secrets.resolve_one(os.environ.get("GITHUB_TOKEN_REF", TOKEN_REF)))
        run = github.run(args.run_id)
        summary, targets = _release(root, run) if run["path"] == IMAGES else _org(root, github, run)
    except ActivationError as failure:
        print(failure, file=sys.stderr)
        return 1

    print(f"\nRun {run['id']}, attempt {run['run_attempt']}, at {run['head_sha'][:12]}: "
          f"{run['display_title']}\n{summary}")
    if input("Activate it? [y/N] ").strip().lower() != "y":
        return 1
    failed = 0
    for slug, profile, role, tags in targets:
        try:
            Session(profile=profile).create_client("iam").tag_role(RoleName=role, Tags=[
                {"Key": "activation-run", "Value": str(run["id"])},
                {"Key": "activation-attempt", "Value": str(run["run_attempt"])},
                *({"Key": key, "Value": value} for key, value in tags.items()),
            ])
            print(f"activated {role} in {slug}")
        except (BotoCoreError, ClientError) as failure:
            print(f"{slug}: {failure}", file=sys.stderr)
            failed = 1
    return failed


def _org(root: Path, github: GitHub, run: dict) -> tuple[str, list]:
    plans = github.plans(run["id"])
    accounts = _read(plans, "activate").split()
    if not accounts:
        raise ActivationError(f"run {run['id']}'s plans name no account to activate")
    with _checkout(root, run["head_sha"]) as tree:
        _render(tree, plans)
    digest = hashlib.sha256(plans).hexdigest()
    return f"Plans sha256:{digest}\nActivates {' '.join(accounts)}", [
        (slug, "homelab-management" if slug == "management" else f"homelab-{slug}-activate", "OrgTofuApply",
         {"activation-plans": digest})
        for slug in accounts
    ]


def _release(root: Path, run: dict) -> tuple[str, list]:
    tag = run["head_branch"]
    signer = _signed_tag(root, tag, run["head_sha"])
    return (f"{tag}, signed by {signer}, on main\nActivates images-release in artifact-signing",
            [("artifact-signing", "homelab-artifact-signing-apply", "images-release", {})])


def _signed_tag(root: Path, tag: str, sha: str) -> str:
    """Who signed the tag GitHub holds, refused unless it's your signing key, it names the run's commit, and
    that commit is on main: GitHub's verification is GitHub's, and a tag can name any commit."""
    git = ["git", "-C", str(root)]
    key = subprocess.run([*git, "config", "user.signingkey"], check=False, capture_output=True, text=True).stdout.strip()
    if not key:
        raise ActivationError("git has no user.signingkey to check the tag's signature against")
    key = key.upper().removeprefix("0X").rstrip("!")
    subprocess.run([*git, "fetch", "--quiet", "origin", f"refs/tags/{tag}"], check=True)
    fetched = subprocess.run([*git, "rev-parse", "FETCH_HEAD"], check=True, capture_output=True, text=True).stdout.strip()
    subprocess.run([*git, "fetch", "--quiet", "origin", "main"], check=True)
    verified = subprocess.run([*git, "verify-tag", "--raw", fetched], check=False, capture_output=True, text=True)
    status = [line.split() for line in verified.stderr.splitlines() if line.startswith("[GNUPG:] ")]
    valid = next((fields for fields in status if fields[1] == "VALIDSIG"), None)
    if verified.returncode or not valid or not any(fpr.upper().endswith(key) for fpr in (valid[2], valid[-1])):
        raise ActivationError(f"{tag} isn't signed by your key {key}:\n{verified.stderr}")
    commit = subprocess.run([*git, "rev-parse", f"{fetched}^{{commit}}"], check=True, capture_output=True,
                            text=True).stdout.strip()
    if commit != sha:
        raise ActivationError(f"{tag} names {commit[:12]}, not the run's {sha[:12]}")
    if subprocess.run([*git, "merge-base", "--is-ancestor", sha, "origin/main"], check=False).returncode:
        raise ActivationError(f"{tag}'s commit {sha[:12]} isn't on main")
    return next((" ".join(fields[3:]) for fields in status if fields[1] == "GOODSIG"), valid[2])


def _repository(root: Path) -> str:
    url = subprocess.run(["git", "-C", str(root), "remote", "get-url", "origin"],
                         check=True, capture_output=True, text=True).stdout.strip()
    match = re.search(r"github\.com[:/]([^/]+/[^/]+?)(?:\.git)?$", url)
    if not match:
        raise ActivationError(f"origin isn't a GitHub repository: {url}")
    return match[1]


class _Unredirected(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class GitHub:
    def __init__(self, repository: str, token: str):
        self.repository = repository
        self.token = token

    def run(self, run_id: int) -> dict:
        """The run, refused unless it's tofu.yml's on main, pushed or dispatched, or images.yml's at a release
        tag, and not finished."""
        run = json.load(self._get(f"/repos/{self.repository}/actions/runs/{run_id}"))
        if run.get("path") == IMAGES:
            if run.get("event") != "push" or not RELEASE.fullmatch(run.get("head_branch") or ""):
                raise ActivationError(f"run {run_id} isn't images.yml's at a release tag: "
                                      f"{run.get('event')} at {run.get('head_branch')}")
        else:
            wanted = {"path": {TOFU}, "event": {"push", "workflow_dispatch"}, "head_branch": {"main"}}
            if wrong := {k: run.get(k) for k, v in wanted.items() if run.get(k) not in v}:
                raise ActivationError(f"run {run_id} isn't tofu.yml's on main, pushed or dispatched, "
                                      f"or images.yml's at a release tag: {wrong}")
        if run["status"] == "completed":
            raise ActivationError(f"run {run_id} has finished: {run['conclusion']}")
        return run

    def plans(self, run_id: int) -> bytes:
        """plans.tar from the run's newest plans artifact."""
        listed = json.load(self._get(f"/repos/{self.repository}/actions/runs/{run_id}/artifacts?name=plans"))
        artifacts = sorted((a for a in listed["artifacts"] if not a["expired"]), key=lambda a: a["created_at"])
        if not artifacts:
            raise ActivationError(f"run {run_id} has no plans artifact")
        # GitHub redirects to its storage, which is given a signed URL and never the token
        location = self._get(artifacts[-1]["archive_download_url"].removeprefix(API)).headers["Location"]
        with urllib.request.urlopen(location, timeout=120) as response, \
                zipfile.ZipFile(io.BytesIO(response.read())) as archive:
            return archive.read("plans.tar")

    def _get(self, path: str):
        request = urllib.request.Request(f"{API}{path}", headers={
            "Authorization": f"Bearer {self.token}", "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
        })
        try:
            return urllib.request.build_opener(_Unredirected).open(request, timeout=60)
        except urllib.error.HTTPError as failure:
            if failure.code == 302:
                return failure
            raise ActivationError(f"GitHub: {failure.code} {failure.read().decode()[:300]}") from None


def _read(plans: bytes, name: str) -> str:
    with tarfile.open(fileobj=io.BytesIO(plans)) as tar:
        member = tar.extractfile(name)
        if member is None:
            raise ActivationError(f"the plans artifact has no {name}")
        return member.read().decode()


class _checkout:
    """The run's commit in a worktree of its own, removed after."""

    def __init__(self, root: Path, sha: str):
        self.root, self.sha = root, sha

    def __enter__(self) -> Path:
        git = ["git", "-C", str(self.root)]
        if subprocess.run([*git, "cat-file", "-e", f"{self.sha}^{{commit}}"], capture_output=True).returncode:
            subprocess.run([*git, "fetch", "--quiet", "origin", self.sha], check=True)
        self.tree = Path(tempfile.mkdtemp(prefix="activate-"))
        subprocess.run([*git, "worktree", "add", "--quiet", "--detach", str(self.tree), self.sha], check=True)
        return self.tree

    def __exit__(self, *_) -> None:
        subprocess.run(["git", "-C", str(self.root), "worktree", "remove", "--force", str(self.tree)], check=True)


def _render(tree: Path, plans: bytes) -> None:
    """Each plan, as tofu shows it, from the stack at the run's commit."""
    with tarfile.open(fileobj=io.BytesIO(plans)) as tar:
        members = tar.getmembers()
        if strays := [m.name for m in members if not (m.isfile() and (m.name == "activate" or PLAN.fullmatch(m.name)))]:
            raise ActivationError(f"the plans artifact holds more than plans: {strays}")
        tar.extractall(tree, filter="data")
    for plan in sorted(m.name for m in members if m.name != "activate"):
        stack = tree / Path(plan).parent
        print(f"\n### {Path(plan).parent.relative_to('tofu')}", flush=True)
        init = subprocess.run(["tofu", f"-chdir={stack}", "init", "-input=false", "-no-color"],
                              capture_output=True, text=True)
        if init.returncode:
            raise ActivationError(f"tofu init in {stack.relative_to(tree)}:\n{init.stdout}{init.stderr}")
        if subprocess.run(["tofu", f"-chdir={stack}", "show", "tfplan"]).returncode:
            raise ActivationError(f"tofu show in {stack.relative_to(tree)} failed")
