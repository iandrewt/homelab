"""Mails the organisation trail's changes to what bounds it, one mail per person, run or alert.

The trail's log group hands `ingest` every write, which it narrows to what's guarded and queues; the
queue hands `digest` five minutes of them at a time, so each origin's changes are one mail. Anything
that is neither a person, a run, the broker nor an AWS service is an alert. Who's who is read from the organisation
and its identity store as it's needed.
"""

import base64
import collections
import gzip
import ipaddress
import json
import logging
import os
import re
import time
from urllib.parse import quote

import boto3
from botocore.exceptions import ClientError

RUNS = os.environ.get("RUNS", "")
TRAIL = os.environ.get("TRAIL", "")
# The seed's, on each release-tier account
RELEASE_POLICY = "Release"
STALE = 900
REQUEST_LIMIT = 2000
LINES = 300

READS = ("Get", "List", "Describe", "Lookup", "Search", "BatchGet")
CHANGES = ("Attach", "Create", "Delete", "Detach", "Provision", "Put", "Update")

# A role or policy the organisation depends on, by the name a change to it carries
FIXED_ROLES = {"OrganizationAccountAccessRole", "OrgTofuApply", "TofuPlan", "Activate", "TofuApply", "tripwires"}
IAM_IDENTITIES = ("User", "AccessKey", "LoginProfile", "OpenIDConnectProvider", "SAMLProvider", "Organizations")

KEYS = {
    "CancelKeyDeletion", "DeleteAlias", "DisableKey", "DisableKeyRotation", "PutKeyPolicy",
    "ScheduleKeyDeletion", "UpdateAlias",
}
BUCKETS = {
    "DeleteBucketPolicy", "DeleteBucketPublicAccessBlock", "PutBucketObjectLockConfiguration",
    "PutBucketPolicy", "PutBucketPublicAccessBlock", "PutBucketVersioning",
}
# Its own resources, and the findings' mail
OWN = ("tripwires", "findings")

# Every change in these services is to what bounds the organisation or watches it
WHOLE = {
    "access-analyzer.amazonaws.com", "account.amazonaws.com", "account-access.amazonaws.com",
    "cloudtrail.amazonaws.com", "guardduty.amazonaws.com", "identitystore.amazonaws.com",
    "organizations.amazonaws.com", "sso-directory.amazonaws.com",
}

# Entra's own addresses in its AzureActiveDirectory service tag, which its provisioning calls SCIM from
ENTRA = tuple(ipaddress.ip_network(n) for n in ("20.190.128.0/18", "40.126.0.0/18"))
DIRECTORY = {"identitystore.amazonaws.com", "sso-directory.amazonaws.com"}

# The broker's roles, which only a person makes in a release-tier account
BROKER = (":role/release/", ":role/broker/")

_organisation: dict = {"read": float("-inf"), "names": {}}
_people: dict[str, str] = {}


def ingest(event, context):
    batch = json.loads(gzip.decompress(base64.b64decode(event["awslogs"]["data"])))
    if batch["messageType"] != "DATA_MESSAGE":
        return
    if batch["logGroup"] != TRAIL:
        raise ValueError(f"Not the trail's log group: {batch['logGroup']}")
    records = [
        compact(record) | {"log": {"stream": batch["logStream"], "time": e["timestamp"]}}
        for e in batch["logEvents"] if guarded(record := json.loads(e["message"]))
    ]
    queue = boto3.client("sqs")
    for i in range(0, len(records), 10):
        queue.send_message_batch(
            QueueUrl=os.environ["QUEUE"],
            Entries=[{"Id": str(n), "MessageBody": json.dumps(r)} for n, r in enumerate(records[i:i + 10])],
        )


def digest(event, context):
    topic = boto3.client("sns")
    for subject, body in mails([json.loads(r["body"]) for r in event["Records"]]):
        topic.publish(TopicArn=os.environ["TOPIC"], Subject=subject[:100], Message=body[:250_000])


def organisation(account: str | None = None) -> dict:
    """Its accounts' names, management and the release tier, read again once stale or asked for an account it lacks."""
    since = time.monotonic() - _organisation["read"]
    if since >= STALE or (account and account not in _organisation["names"] and since >= 60):
        org = boto3.client("organizations")
        policies = [p["Id"] for page in org.get_paginator("list_policies").paginate(Filter="SERVICE_CONTROL_POLICY")
                    for p in page["Policies"] if p["Name"] == RELEASE_POLICY]
        _organisation.update(
            read=time.monotonic(),
            names={a["Id"]: a["Name"] for page in org.get_paginator("list_accounts").paginate() for a in page["Accounts"]},
            management=org.describe_organization()["Organization"]["MasterAccountId"],
            release={t["TargetId"] for p in policies
                     for page in org.get_paginator("list_targets_for_policy").paginate(PolicyId=p)
                     for t in page["Targets"] if t["Type"] == "ACCOUNT"},
        )
    return _organisation


def is_change(record: dict) -> bool:
    # readOnly is the service's word, and some call a read a write: ListOrganizationsFeatures
    return not record.get("readOnly") and not record["eventName"].startswith(READS)


def guarded(record: dict) -> bool:
    source, name = record.get("eventSource", ""), record.get("eventName", "")
    identity = record.get("userIdentity", {})
    # EC2 holding an account to the organisation's declarative policy, every region, daily: only the policy changes it
    if (record.get("serviceEventDetails") or {}).get("managedBy") == "declarative-policy":
        return False
    # Entra provisioning what Entra decided and audits; SCIM from anywhere else stays an alert
    if source in DIRECTORY and identity.get("type") == "Unknown" and from_entra(record.get("sourceIPAddress", "")):
        return False
    if identity.get("type") == "Root" and not identity.get("invokedBy") and record.get("eventType") != "AwsServiceEvent":
        return True
    if source == "sts.amazonaws.com":
        role = (record.get("requestParameters") or {}).get("roleArn", "")
        return name == "AssumeRoot" or (name == "AssumeRole" and role.endswith(":role/OrganizationAccountAccessRole"))
    if not is_change(record):
        return False
    request = json.dumps(record.get("requestParameters") or {})
    account = record.get("recipientAccountId")
    org = organisation(account)
    # A function's runtime opening its own stream
    if source == "logs.amazonaws.com" and name == "CreateLogStream":
        return False
    if account in org["release"] or source in WHOLE:
        return True
    if source == "sso.amazonaws.com":
        return name.startswith(CHANGES) and name != "CreateToken"
    if source == "iam.amazonaws.com":
        return account == org["management"] or fixed_iam(name, record.get("requestParameters") or {})
    if source == "kms.amazonaws.com":
        return name in KEYS or (name == "CreateKey" and '"bypassPolicyLockoutSafetyCheck": true' in request)
    if source == "s3.amazonaws.com":
        return name in BUCKETS
    if source == "logs.amazonaws.com":
        return name.endswith("SubscriptionFilter") or (name == "DeleteLogGroup" and "cloudtrail" in request)
    if source == "events.amazonaws.com":
        return account == org["management"] or any(own in request for own in OWN)
    if source in {"lambda.amazonaws.com", "sqs.amazonaws.com", "sns.amazonaws.com", "monitoring.amazonaws.com"}:
        return any(own in request for own in OWN)
    return False


def fixed_iam(name: str, request: dict) -> bool:
    if any(part in name for part in IAM_IDENTITIES):
        return True
    role = request.get("roleName", "")
    if role in FIXED_ROLES or role.startswith("tofu-state-"):
        return True
    paths = [request.get("path", ""), request.get("policyArn", ""), request.get("permissionsBoundary", "")]
    return any(p.startswith(("/org/", "/tofu-state/")) or ":policy/org/" in p for p in paths)


def compact(record: dict) -> dict:
    request = json.dumps(record.get("requestParameters"), separators=(",", ":"))
    kept = {k: v for k, v in record.items() if k not in {"responseElements", "tlsDetails", "resources"}}
    if len(request) > REQUEST_LIMIT:
        kept["requestParameters"] = request[:REQUEST_LIMIT] + "..."
    return kept


def unique(records: list[dict]) -> list[dict]:
    """One record per action: a call across accounts is logged in both, the caller's naming who made it."""
    kept = {}
    for r in records:
        key = r.get("sharedEventID") or r["eventID"]
        if key not in kept or len(json.dumps(r.get("userIdentity"))) > len(json.dumps(kept[key].get("userIdentity"))):
            kept[key] = r
    return sorted(kept.values(), key=lambda r: r["eventTime"])


def from_entra(address: str) -> bool:
    try:
        return any(ipaddress.ip_address(address) in network for network in ENTRA)
    except ValueError:
        return False


def bootstrap(record: dict) -> bool:
    issuer = record.get("userIdentity", {}).get("sessionContext", {}).get("sessionIssuer", {}).get("arn", "")
    role = (record.get("requestParameters") or {}) if isinstance(record.get("requestParameters"), dict) else {}
    return issuer.endswith(":role/OrganizationAccountAccessRole") or (
        record["eventName"] == "AssumeRole" and role.get("roleArn", "").endswith(":role/OrganizationAccountAccessRole"))


def origin(record: dict) -> tuple[str, str]:
    """A person by trusted identity propagation, a run by its session, the broker, an AWS service, or neither."""
    identity = record.get("userIdentity", {})
    person = (identity.get("onBehalfOf") or {}).get("userId")
    if person:
        return "person", person
    issuer = identity.get("sessionContext", {}).get("sessionIssuer", {}).get("arn", "")
    # The account a call reaches logs only the caller's principal ID, which ends in its session's name
    session = (identity.get("arn") or identity.get("principalId", "")).rsplit("/", 1)[-1].rsplit(":", 1)[-1]
    if bootstrap(record):
        # Nothing unattended uses it
        return "alert", principal(record)
    if any(path in issuer for path in BROKER) and issuer.split(":")[4] in organisation()["release"]:
        return "broker", issuer.rsplit("/", 1)[-1]
    if identity.get("type") in {"AssumedRole", "AWSAccount"} and re.fullmatch(r"\d+-\d+(?:-[a-z]+)?", session) and ":role/aws-service-role/" not in issuer:
        return "run", session.split("-")[0]
    if (identity.get("type") == "AWSService" or identity.get("invokedBy") or record.get("eventType") == "AwsServiceEvent"
            or ":role/aws-service-role/" in issuer):
        return "service", ""
    return "alert", principal(record)


def activation(record: dict) -> str | None:
    if record["eventName"] != "TagRole" or record.get("errorCode"):
        return None
    request = record.get("requestParameters") or {}
    if not isinstance(request, dict) or request.get("roleName") not in {"OrgTofuApply", "images-release"}:
        return None
    tags = {t["key"]: t["value"] for t in request.get("tags", [])}
    return f"run {tags.get('activation-run', '?')} attempt {tags.get('activation-attempt', '?')}"


def account(record: dict) -> str:
    number = record.get("recipientAccountId", "?")
    return organisation(number)["names"].get(number, number)


def person_name(records: list[dict], person: str) -> str:
    if person not in _people:
        try:
            user = boto3.client("identitystore").describe_user(IdentityStoreId=os.environ["IDENTITY_STORE"], UserId=person)
            _people[person] = user.get("DisplayName") or user["UserName"]
        except ClientError:
            logging.exception("Couldn't name %s", person)
            # An Identity Center session is named for its user, and bootstrap's isn't
            sessions = [r.get("userIdentity", {}).get("arn", "") for r in records]
            return next((arn.rsplit("/", 1)[-1] for arn in sessions if "/AWSReservedSSO_" in arn), f"a person ({person})")
    return _people[person]


def twice(part) -> str:
    """A part of a CloudWatch console path, which it encodes twice, % as $."""
    return quote(quote(str(part), safe=""), safe="").replace("%", "$")


def console(record: dict) -> str:
    """The record in the trail's log group, in Security Tooling."""
    log = record.get("log")
    if not log:
        return ""
    region = os.environ["AWS_REGION"]
    query = "$26".join(f"{k}$3D{twice(v)}" for k, v in {
        "filterPattern": f'{{ $.eventID = "{record["eventID"]}" }}', "start": log["time"] - 60_000, "end": log["time"] + 60_000,
    }.items())
    return (f"https://{region}.console.aws.amazon.com/cloudwatch/home?region={region}#logsV2:log-groups/log-group/"
            f"{twice(TRAIL)}/log-events/{twice(log['stream'])}$3F{query}")


def target(record: dict) -> str:
    request = record.get("requestParameters")
    if not isinstance(request, dict):
        return ""
    for key in ("roleName", "policyId", "policyArn", "name", "keyId", "targetId", "accountId", "functionName",
                "queueUrl", "topicArn", "logGroupName", "bucketName", "roleArn", "permissionSetArn", "userName"):
        if request.get(key):
            return str(request[key])
    return ""


def line(record: dict) -> str:
    refused = f"  REFUSED {record['errorCode']}" if record.get("errorCode") else ""
    link = console(record)
    return (f"{record['eventTime']}  {account(record)} {record.get('awsRegion', '?')}  "
            f"{record['eventSource'].split('.')[0]} {record['eventName']} {target(record)}{refused}"
            + (f"\n    {link}" if link else ""))


def summary(records: list[dict]) -> str:
    counts = collections.defaultdict(collections.Counter)
    for r in records:
        counts[account(r)][f"{r['eventSource'].split('.')[0]} {r['eventName']}"] += 1
    return "\n".join(f"  {acct}: " + ", ".join(f"{event} x{n}" for event, n in events.most_common())
                     for acct, events in sorted(counts.items()))


def accounts_of(records: list[dict]) -> str:
    names = sorted({account(r) for r in records})
    return ", ".join(names) if len(names) <= 3 else f"{len(names)} accounts"


def mails(records: list[dict]):
    groups = collections.defaultdict(list)
    for r in unique(records):
        groups[origin(r)].append(r)
    activators = {}
    for (kind, who), rs in groups.items():
        for r in rs:
            if (what := activation(r)) and kind in {"person", "broker"}:
                activators[what.split()[1]] = person_name(rs, who) if kind == "person" else f"the broker, as {who}"

    for (kind, who), rs in groups.items():
        refused = sum(1 for r in rs if r.get("errorCode"))
        refusals = f", {refused} refused" if refused else ""
        if kind == "alert":
            listed = "\n".join(line(r) for r in rs[:LINES])
            yield (f"Tripwires: ALERT {len(rs)} changes by {who} in {accounts_of(rs)}{refusals}",
                   f"{detail(rs[0])}\n\nEvents:\n{listed}")
            continue
        activated = sorted({a for r in rs if (a := activation(r))})
        headline = f"activated {', '.join(activated)}" if activated else f"{len(rs)} changes in {accounts_of(rs)}"
        if kind == "person":
            name = person_name(rs, who)
            subject, head = f"Tripwires: {name}: {headline}", f"{name}, by trusted identity propagation ({who})"
        elif kind == "broker":
            subject, head = f"Tripwires: the broker as {who}: {headline}", f"The broker, as {who}"
        elif kind == "run":
            subject = f"Tripwires: run {who}: {len(rs)} changes in {accounts_of(rs)}"
            head = f"Run {who}{RUNS and f' ({RUNS}{who})'}, activated by {activators.get(who, 'an earlier mail')}"
        else:
            subject, head = f"Tripwires: AWS services: {len(rs)} changes in {accounts_of(rs)}", "AWS services, acting on their own"
        parts = [f"{head}, {rs[0]['eventTime']} to {rs[-1]['eventTime']}"]
        if activated:
            parts.append("Activated:\n" + "\n".join(
                f"  {a} in " + ", ".join(sorted({account(r) for r in rs if activation(r) == a})) for a in activated))
        parts.append("Changes:\n" + summary(rs))
        listed = [line(r) for r in rs[:LINES]]
        if len(rs) > LINES:
            listed.append(f"...and {len(rs) - LINES} more")
        parts.append("Events:\n" + "\n".join(listed))
        yield subject + refusals, "\n\n".join(parts)


def principal(record: dict) -> str:
    identity = record.get("userIdentity", {})
    return (identity.get("arn") or identity.get("principalId") or identity.get("type", "?")).split("/", 1)[-1]


def detail(record: dict) -> str:
    identity = record.get("userIdentity", {})
    failed = record.get("errorCode")
    request = record.get("requestParameters")
    return "\n".join([
        "Neither a person, a run, the broker nor an AWS service changed something guarded. The first:",
        "",
        f"{record['eventSource']} {record['eventName']}, at {record['eventTime']}",
        f"By:      {identity.get('arn') or identity.get('principalId', '?')} ({identity.get('type', '?')})",
        f"In:      {account(record)} ({record.get('recipientAccountId', '?')}), {record.get('awsRegion', '?')}",
        f"From:    {record.get('sourceIPAddress', '?')}, {record.get('userAgent', '?')}",
        f"Result:  {f'{failed}: ' + record.get('errorMessage', '') if failed else 'succeeded'}",
        f"Request: {request if isinstance(request, str) else json.dumps(request, separators=(',', ':'))}",
        f"Event:   {record['eventID']} {console(record)}",
    ])
