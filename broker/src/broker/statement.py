"""What you approve: one statement, which the page shows you and the executor rebuilds from what it checked
itself, so the YubiKey signs what you saw. Its first line is its version and purpose, so an assertion for one
action never passes as another."""

import hashlib
import re

VERSION = "approvals/v1"
# Every value is one token: no space or newline can make a field read as two
VALUE = re.compile(r"[A-Za-z0-9._:+/@-]{1,160}")


def release(*, request: str, stage: str, kind: str, subject: str, version: str, tag: str, signer: str, commit: str,
            run: int, attempt: int) -> str:
    return _lines("release", [
        [("request", request)],
        [("stage", stage), (kind, subject), ("version", version)],
        [("tag", tag), ("signed-by", signer)],
        [("commit", commit)],
        [("run", str(run)), ("attempt", str(attempt))],
    ])


def management(*, request: str, user: str, permission_set: str, account: str, until: str) -> str:
    return _lines("management", [
        [("request", request)],
        [("user", user), ("set", permission_set), ("account", account)],
        [("until", until)],
    ])


def challenge(statement: str) -> bytes:
    """The WebAuthn challenge: the statement's hash, length-prefixed so no statement is a prefix of another's."""
    body = statement.encode("ascii")
    return hashlib.sha256(len(body).to_bytes(4, "big") + body).digest()


def _lines(action: str, lines: list[list[tuple[str, str]]]) -> str:
    for line in lines:
        for name, value in line:
            if not VALUE.fullmatch(value):
                raise ValueError(f"{name} isn't one plain value: {value!r}")
    return "\n".join([f"{VERSION}/{action}", *(" ".join(f"{n}={v}" for n, v in line) for line in lines)]) + "\n"
