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
    sections = profile_sections(ROLES, {"Network": "network", "Tofu State": "tofu-state"}, "homelab", "/bin/homelab")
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
