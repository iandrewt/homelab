from homelab.aws import profile_sections, replace_sections

CONFIG = """[sso-session homelab]
sso_start_url = https://example.awsapps.com/start

[profile homelab-management]
sso_session = homelab

[profile homelab-state-network]
role_arn = arn:aws:iam::111111111111:role/tofu-state/tofu-state-network
source_profile = homelab-state

[services b2-s3]
s3 =
  endpoint_url = https://example.com
"""

ROLES = [
    {"accountId": "222222222222", "accountName": "Network", "roleArn": "arn:aws:iam::222222222222:role/org/tofu-plan"},
    {"accountId": "111111111111", "accountName": "Tofu State",
     "roleArn": "arn:aws:iam::111111111111:role/tofu-state/tofu-state-network"},
    {"accountId": "222222222222", "accountName": "Network", "roleArn": "arn:aws:iam::222222222222:role/octodns"},
]


def test_profiles_are_what_the_layers_and_teams_name_and_nothing_else_moves():
    sections = profile_sections(ROLES, {"Network": "network", "Tofu State": "tofu-state"}, "homelab", "/bin/homelab")
    assert list(sections) == ["homelab-state-network", "homelab-network-octodns", "homelab-network-plan"]

    written = replace_sections(CONFIG, sections)

    assert "source_profile = homelab-state" not in written
    assert written.count("[profile homelab-state-network]") == 1
    assert written.endswith(sections["homelab-network-plan"].rstrip("\n") + "\n")
    for kept in ("[sso-session homelab]", "[profile homelab-management]\nsso_session = homelab\n",
                 "[services b2-s3]\ns3 =\n  endpoint_url = https://example.com\n"):
        assert kept in written
    assert replace_sections(written, sections) == written
