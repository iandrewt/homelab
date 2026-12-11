import hashlib
import json
from datetime import UTC, datetime, timedelta

from botocore.session import Session
from botocore.tokens import SSOTokenProvider
from botocore.utils import JSONFileCache
from homelab import aws_credentials
from homelab.aws import profile_sections, replace_sections

CONFIG = """[sso-session homelab]
sso_start_url = https://example.awsapps.com/start

[profile homelab-management]
sso_session = homelab

[profile homelab-state-network]
role_arn = arn:aws:iam::111111111111:role/tofu-state/tofu-state-network
source_profile = homelab-state

[profile homelab-network-tofu-plan]
credential_process = /bin/homelab aws credentials arn:aws:iam::222222222222:role/org/tofu-plan --session-name homelab-network-tofu-plan --sso-session homelab

[profile homelab-elsewhere-plan]
credential_process = /bin/homelab aws credentials arn:aws:iam::333333333333:role/org/TofuPlan --session-name homelab-elsewhere-plan --sso-session elsewhere

[services b2-s3]
s3 =
  endpoint_url = https://example.com
"""

ROLES = [
    {"accountId": "222222222222", "accountName": "Network", "roleArn": "arn:aws:iam::222222222222:role/org/TofuPlan"},
    {"accountId": "111111111111", "accountName": "Tofu State",
     "roleArn": "arn:aws:iam::111111111111:role/tofu-state/tofu-state-network"},
    {"accountId": "222222222222", "accountName": "Network", "roleArn": "arn:aws:iam::222222222222:role/octodns"},
    {"accountId": "222222222222", "accountName": "Network", "roleArn": "arn:aws:iam::222222222222:role/org/Activate"},
]


def test_profiles_are_what_the_layers_and_teams_name_a_revoked_one_goes_and_nothing_else_moves():
    sections = profile_sections(ROLES, {"Network": "network", "Tofu State": "tofu-state"}, "homelab",
                                "/bin/python -I /x/aws-credentials.py")
    assert list(sections) == [
        "homelab-state-network", "homelab-network-octodns", "homelab-network-activate", "homelab-network-plan",
    ]

    written = replace_sections(CONFIG, sections, "homelab")

    assert "source_profile = homelab-state" not in written
    assert "homelab-network-tofu-plan" not in written
    assert written.count("[profile homelab-state-network]") == 1
    assert written.endswith(sections["homelab-network-plan"].rstrip("\n") + "\n")
    for kept in ("[sso-session homelab]", "[profile homelab-management]\nsso_session = homelab\n",
                 "[profile homelab-elsewhere-plan]\n",
                 "[services b2-s3]\ns3 =\n  endpoint_url = https://example.com\n"):
        assert kept in written
    assert replace_sections(written, sections, "homelab") == written


def test_a_token_refreshed_here_is_the_one_the_cli_takes_next(tmp_path, monkeypatch):
    start, expiry = "https://example.awsapps.com/start", "%Y-%m-%dT%H:%M:%SZ"
    monkeypatch.setattr(aws_credentials, "AWS", tmp_path)
    cache = tmp_path / "sso" / "cache"
    cache.mkdir(parents=True)
    (cache / f"{hashlib.sha1(b'homelab').hexdigest()}.json").write_text(json.dumps({
        "startUrl": start, "region": "ap-southeast-2", "accessToken": "old",
        "expiresAt": (datetime.now(UTC) + timedelta(minutes=5)).strftime(expiry),
        "clientId": "client", "clientSecret": "secret", "refreshToken": "refresh",
        "registrationExpiresAt": (datetime.now(UTC) + timedelta(days=30)).strftime(expiry),
    }))
    sent = []
    monkeypatch.setattr(aws_credentials, "_call", lambda request, _: sent.append(json.loads(request.data)) or {
        "accessToken": "new", "expiresIn": 28800, "tokenType": "Bearer"})

    assert aws_credentials.token("homelab", "ap-southeast-2") == "new"
    assert sent == [{"clientId": "client", "clientSecret": "secret", "grantType": "refresh_token",
                     "refreshToken": "refresh"}]

    config = tmp_path / "config"
    config.write_text(f"[profile p]\nsso_session = homelab\n\n[sso-session homelab]\n"
                      f"sso_region = ap-southeast-2\nsso_start_url = {start}\n")
    monkeypatch.setenv("AWS_CONFIG_FILE", str(config))
    provider = SSOTokenProvider(Session(profile="p"), cache=JSONFileCache(cache))
    assert provider.load_token().get_frozen_token().token == "new"
