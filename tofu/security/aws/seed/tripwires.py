"""Mails the organisation trail's changes to what bounds it, one mail per person, run or alert.

The trail's log group invokes it with what the subscription matched, which it narrows to what's
guarded and queues; the queue hands it back every five minutes, so each origin's changes in that
time are one mail. Anything that is neither a person, a run nor an AWS service mails at once.
"""

import base64
import collections
import gzip
import json
import os
import re

import boto3

ACCOUNTS = json.loads(os.environ.get("ACCOUNTS", "{}"))
RELEASE = set(json.loads(os.environ.get("RELEASE", "[]")))
MANAGEMENT = os.environ.get("MANAGEMENT", "")
PEOPLE = json.loads(os.environ.get("PEOPLE", "{}"))
RUNS = os.environ.get("RUNS", "")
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
# Its own resources, and what it replaces until that's gone
OWN = ("tripwires", "guardrails", "findings")

# Every change in these services is to what bounds the organisation or watches it
WHOLE = {
    "access-analyzer.amazonaws.com", "account.amazonaws.com", "account-access.amazonaws.com",
    "cloudtrail.amazonaws.com", "guardduty.amazonaws.com", "identitystore.amazonaws.com",
    "organizations.amazonaws.com", "sso-directory.amazonaws.com",
}


def handler(event, context):
    if "awslogs" in event:
        ingest(event)
    else:
        digest([json.loads(r["body"]) for r in event["Records"]])


def ingest(event):
    batch = json.loads(gzip.decompress(base64.b64decode(event["awslogs"]["data"])))
    if batch["messageType"] != "DATA_MESSAGE":
        return
    records = [compact(r) for r in (json.loads(e["message"]) for e in batch["logEvents"]) if guarded(r)]
    queue = boto3.client("sqs")
    for i in range(0, len(records), 10):
        queue.send_message_batch(
            QueueUrl=os.environ["QUEUE"],
            Entries=[{"Id": str(n), "MessageBody": json.dumps(r)} for n, r in enumerate(records[i:i + 10])],
        )


def digest(records):
    topic = boto3.client("sns")
    for subject, body in mails(records):
        topic.publish(TopicArn=os.environ["TOPIC"], Subject=subject[:100], Message=body[:250_000])


def is_change(record: dict) -> bool:
    # readOnly is the service's word, and some call a read a write: ListOrganizationsFeatures
    return not record.get("readOnly") and not record["eventName"].startswith(READS)


def guarded(record: dict) -> bool:
    source, name = record.get("eventSource", ""), record.get("eventName", "")
    identity = record.get("userIdentity", {})
    if identity.get("type") == "Root" and not identity.get("invokedBy") and record.get("eventType") != "AwsServiceEvent":
        return True
    if source == "sts.amazonaws.com":
        role = (record.get("requestParameters") or {}).get("roleArn", "")
        return name == "AssumeRoot" or (name == "AssumeRole" and role.endswith(":role/OrganizationAccountAccessRole"))
    if not is_change(record):
        return False
    request = json.dumps(record.get("requestParameters") or {})
    account = record.get("recipientAccountId")
    if account in RELEASE or source in WHOLE:
        return True
    if source == "sso.amazonaws.com":
        return name.startswith(CHANGES) and name != "CreateToken"
    if source == "iam.amazonaws.com":
        return account == MANAGEMENT or fixed_iam(name, record.get("requestParameters") or {})
    if source == "kms.amazonaws.com":
        return name in KEYS or (name == "CreateKey" and '"bypassPolicyLockoutSafetyCheck": true' in request)
    if source == "s3.amazonaws.com":
        return name in BUCKETS
    if source == "logs.amazonaws.com":
        return name.endswith("SubscriptionFilter") or (name == "DeleteLogGroup" and "cloudtrail" in request)
    if source == "events.amazonaws.com":
        return account == MANAGEMENT or any(own in request for own in OWN)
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


def bootstrap(record: dict) -> bool:
    issuer = record.get("userIdentity", {}).get("sessionContext", {}).get("sessionIssuer", {}).get("arn", "")
    role = (record.get("requestParameters") or {}) if isinstance(record.get("requestParameters"), dict) else {}
    return issuer.endswith(":role/OrganizationAccountAccessRole") or (
        record["eventName"] == "AssumeRole" and role.get("roleArn", "").endswith(":role/OrganizationAccountAccessRole"))


def origin(record: dict) -> tuple[str, str]:
    """A person by trusted identity propagation, a run by its session, an AWS service, or neither."""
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
    if identity.get("type") in {"AssumedRole", "AWSAccount"} and re.fullmatch(r"\d+-\d+", session) and ":role/aws-service-role/" not in issuer:
        return "run", session.split("-")[0]
    if (identity.get("type") == "AWSService" or identity.get("invokedBy") or record.get("eventType") == "AwsServiceEvent"
            or ":role/aws-service-role/" in issuer):
        return "service", ""
    return "alert", principal(record)


def activation(record: dict) -> str | None:
    if record["eventName"] != "TagRole" or record.get("errorCode"):
        return None
    request = record.get("requestParameters") or {}
    if not isinstance(request, dict) or request.get("roleName") != "OrgTofuApply":
        return None
    tags = {t["key"]: t["value"] for t in request.get("tags", [])}
    return f"run {tags.get('activation-run', '?')} attempt {tags.get('activation-attempt', '?')}"


def account(record: dict) -> str:
    number = record.get("recipientAccountId", "?")
    return ACCOUNTS.get(number, number)


def person_name(records: list[dict], person: str) -> str:
    if person in PEOPLE:
        return PEOPLE[person]
    # An Identity Center session is named for its user, and bootstrap's isn't
    for r in records:
        arn = r.get("userIdentity", {}).get("arn", "")
        if "/AWSReservedSSO_" in arn:
            return arn.rsplit("/", 1)[-1]
    return f"a person ({person})"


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
    return (f"{record['eventTime']}  {account(record)} {record.get('awsRegion', '?')}  "
            f"{record['eventSource'].split('.')[0]} {record['eventName']} {target(record)}{refused}")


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
            if (what := activation(r)) and kind == "person":
                activators[what.split()[1]] = person_name(rs, who)

    for (kind, who), rs in groups.items():
        refused = sum(1 for r in rs if r.get("errorCode"))
        refusals = f", {refused} refused" if refused else ""
        if kind == "alert":
            listed = "\n".join(line(r) for r in rs[:LINES])
            yield (f"Tripwires: ALERT {len(rs)} changes by {who} in {accounts_of(rs)}{refusals}",
                   f"{detail(rs[0])}\n\nEvents:\n{listed}")
            continue
        activated = sorted({a for r in rs if (a := activation(r))})
        if kind == "person":
            name = person_name(rs, who)
            headline = f"activated {', '.join(activated)}" if activated else f"{len(rs)} changes in {accounts_of(rs)}"
            subject, head = f"Tripwires: {name}: {headline}", f"{name}, by trusted identity propagation ({who})"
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
        "Neither a person, a run nor an AWS service changed something guarded. The first:",
        "",
        f"{record['eventSource']} {record['eventName']}, at {record['eventTime']}",
        f"By:      {identity.get('arn') or identity.get('principalId', '?')} ({identity.get('type', '?')})",
        f"In:      {account(record)} ({record.get('recipientAccountId', '?')}), {record.get('awsRegion', '?')}",
        f"From:    {record.get('sourceIPAddress', '?')}, {record.get('userAgent', '?')}",
        f"Result:  {f'{failed}: ' + record.get('errorMessage', '') if failed else 'succeeded'}",
        f"Request: {request if isinstance(request, str) else json.dumps(request, separators=(',', ':'))}",
        f"Event:   {record['eventID']}",
    ])
