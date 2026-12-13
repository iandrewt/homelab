"""A YubiKey's assertion over a statement, checked against the approvers compiled in: never a credential the
request names, and never one that syncs."""

import base64
import json
from dataclasses import dataclass

from webauthn import verify_authentication_response
from webauthn.helpers.structs import CredentialDeviceType

from . import statement


class Refused(Exception):
    pass


@dataclass(frozen=True)
class Approver:
    name: str
    credential_id: bytes
    public_key: bytes  # COSE, as fido2-cred makes it


def check(credential: dict, text: str, approvers: list[Approver], counters: dict[bytes, int], rp_id: str,
          origin: str) -> tuple[Approver, int]:
    """Who approved text, and their key's new counter, which the caller claims in the ledger before acting."""
    raw_id = _unb64(credential.get("rawId") or credential.get("id") or "")
    approver = next((a for a in approvers if a.credential_id == raw_id), None)
    if approver is None:
        raise Refused("not an approver's key")
    client = json.loads(_unb64(credential["response"]["clientDataJSON"]))
    # py_webauthn reads these and checks neither: an assertion made inside another origin's frame is refused
    if client.get("crossOrigin") or "topOrigin" in client:
        raise Refused("made across origins")
    try:
        verified = verify_authentication_response(
            credential=credential, expected_challenge=statement.challenge(text), expected_rp_id=rp_id,
            expected_origin=origin, credential_public_key=approver.public_key,
            credential_current_sign_count=counters.get(approver.credential_id, 0), require_user_verification=True)
    except Exception as failure:
        raise Refused(f"assertion: {failure}") from failure
    if verified.credential_device_type != CredentialDeviceType.SINGLE_DEVICE or verified.credential_backed_up:
        raise Refused("a key that can sync elsewhere")
    if not verified.user_verified:
        raise Refused("no PIN")
    return approver, verified.new_sign_count


def _unb64(value: str) -> bytes:
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))
