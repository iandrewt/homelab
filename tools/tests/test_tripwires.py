"""The trail's tripwires: what's guarded, and whose mail each change lands in."""

import importlib.util
import json
from pathlib import Path

import pytest

MANAGEMENT, IDENTITY = "111111111111", "222222222222"
PERSON = "499e64f8-0000-0000-0000-000000000000"


@pytest.fixture(scope="module")
def tripwires():
    path = Path(__file__).parents[2] / "tofu/security/aws/tripwires/tripwires.py"
    spec = importlib.util.spec_from_file_location("tripwires", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    module.TRAIL = "/aws/cloudtrail/management-events"
    module._organisation.update(read=float("inf"), names={MANAGEMENT: "management", IDENTITY: "identity"},
                                management=MANAGEMENT, release=set())
    module._people[PERSON] = "Someone"
    return module


def event(name, source, account=MANAGEMENT, identity=None, request=None, **extra):
    return {
        "eventID": extra.pop("eventID", f"{name}-{account}"), "eventName": name, "eventSource": f"{source}.amazonaws.com",
        "eventTime": "2026-12-08T00:00:00Z", "recipientAccountId": account, "readOnly": False,
        "userIdentity": identity or {}, "requestParameters": request or {}, **extra,
    }


def person(role, account=MANAGEMENT):
    return {"type": "AssumedRole", "arn": f"arn:aws:sts::{account}:assumed-role/{role}/session",
            "onBehalfOf": {"userId": PERSON}, "sessionContext": {"sessionIssuer": {"arn": f"arn:aws:iam::{account}:role/{role}"}}}


def run(role, session="47982354701-1", account=MANAGEMENT):
    return {"type": "AssumedRole", "arn": f"arn:aws:sts::{account}:assumed-role/{role}/{session}",
            "sessionContext": {"sessionIssuer": {"arn": f"arn:aws:iam::{account}:role/{role}"}}}


def test_reads_and_sign_ins_are_not_changes(tripwires):
    # CloudTrail calls both writes, and between them they were a quarter of the old mail
    assert not tripwires.guarded(event("ListOrganizationsFeatures", "iam"))
    assert not tripwires.guarded(event("CreateToken", "sso"))
    assert tripwires.guarded(event("CreateAccountAssignment", "sso"))


def test_a_persons_sessions_are_one_mail_headed_by_what_they_activated(tripwires):
    records = [
        event("TagRole", "iam", identity=person("Activate"),
              request={"roleName": "OrgTofuApply", "tags": [{"key": "activation-run", "value": "1"}, {"key": "activation-attempt", "value": "1"}]}),
        event("UpdatePolicy", "organizations", identity=person("AWSReservedSSO_ManagementAdministrator_x")),
        event("PutRolePolicy", "iam", IDENTITY, identity=person("OrganizationAccountAccessRole", IDENTITY), request={"roleName": "TofuPlan"}),
    ]
    [(subject, body)] = list(tripwires.mails(records))
    assert subject == "Tripwires: Someone: activated run 1 attempt 1"
    assert "identity: iam PutRolePolicy x1" in body


def test_a_run_is_its_receipt_but_never_through_bootstrap(tripwires):
    # The account a call reaches logs only the caller's principal ID
    elsewhere = {"type": "AWSAccount", "principalId": "AROAEXAMPLE:47982354701-1"}
    records = [
        event("UpdatePolicy", "organizations", identity=run("OrgTofuApply")),
        event("CreateAccountAssignment", "sso", identity=elsewhere),
        event("AssumeRole", "sts", IDENTITY, identity=run("OrgTofuApply"),
              request={"roleArn": f"arn:aws:iam::{IDENTITY}:role/OrganizationAccountAccessRole"}),
    ]
    subjects = sorted(subject for subject, _ in tripwires.mails(records))
    assert subjects == [
        "Tripwires: ALERT 1 changes by OrgTofuApply/47982354701-1 in identity",
        "Tripwires: run 47982354701: 2 changes in management",
    ]


def test_a_call_logged_in_both_accounts_is_listed_once_by_its_caller(tripwires):
    caller = event("DeleteAccountAssignment", "sso", IDENTITY, identity=person("AWSReservedSSO_Administrator_x", IDENTITY),
                   eventID="a", sharedEventID="shared")
    reached = event("DeleteAccountAssignment", "sso", identity={"type": "AWSAccount", "principalId": "AROAEXAMPLE:session"},
                    eventID="b", sharedEventID="shared")
    [(subject, _)] = list(tripwires.mails([reached, caller]))
    assert subject == "Tripwires: Someone: 1 changes in identity"


def test_the_subscription_hands_over_compressed_batches(tripwires, monkeypatch):
    import base64
    import gzip

    sent = []
    monkeypatch.setenv("QUEUE", "queue")
    monkeypatch.setattr(tripwires.boto3, "client", lambda _: type("SQS", (), {"send_message_batch": lambda self, **kw: sent.append(kw)})())
    trail = [event("UpdatePolicy", "organizations", identity=run("OrgTofuApply")), event("ListOrganizationsFeatures", "iam")]
    payload = {"messageType": "DATA_MESSAGE", "logGroup": tripwires.TRAIL, "logStream": "stream",
               "logEvents": [{"message": json.dumps(r), "timestamp": 0} for r in trail]}
    tripwires.ingest({"awslogs": {"data": base64.b64encode(gzip.compress(json.dumps(payload).encode())).decode()}}, None)
    assert [json.loads(e["MessageBody"])["eventName"] for batch in sent for e in batch["Entries"]] == ["UpdatePolicy"]


def test_a_drain_mails_what_separate_deliveries_brought_then_deletes_it(tripwires, monkeypatch):
    caller = event("DeleteAccountAssignment", "sso", IDENTITY, identity=person("AWSReservedSSO_Administrator_x", IDENTITY),
                   eventID="a", sharedEventID="shared")
    reached = event("DeleteAccountAssignment", "sso", identity={"type": "AWSAccount", "principalId": "AROAEXAMPLE:session"},
                    eventID="b", sharedEventID="shared")
    waiting = [[{"Body": json.dumps(reached), "ReceiptHandle": "b"}], [{"Body": json.dumps(caller), "ReceiptHandle": "a"}], []]
    calls = []

    class Client:
        def receive_message(self, **_):
            return {"Messages": waiting.pop(0)}

        def publish(self, **kw):
            calls.append(("mail", kw["Subject"]))

        def delete_message_batch(self, **kw):
            calls.append(("deleted", sorted(e["ReceiptHandle"] for e in kw["Entries"])))

    monkeypatch.setenv("QUEUE", "queue")
    monkeypatch.setenv("TOPIC", "topic")
    monkeypatch.setattr(tripwires.boto3, "client", lambda _: Client())
    tripwires.digest({}, type("Context", (), {"get_remaining_time_in_millis": lambda self: 100_000})())
    assert calls == [("mail", "Tripwires: Someone: 1 changes in identity"), ("deleted", ["a", "b"])]
