---
paths:
  - "tofu/identity/**"
  - "tofu/platform/aws/**"
  - "tofu/platform/azure/**"
  - "tofu/security/**"
  - "tofu/policy/**"
  - "tofu/modules/tofu-plan/**"
  - "tofu/modules/entra-app/**"
  - ".github/workflows/tofu.yml"
  - "**/stack.tm.hcl"
  - "mise.toml"
---

# Identity

Entra ID P2: tokens carry groups as **object IDs**.
**Groups decide**: `Administrators` and one per team (`Security` is a team), made by
`tofu/identity/entra/directory`. Each consumer looks groups up by display name at plan time and
maps the IDs back itself: Proxmox gets a `<object id>-entra` group per grant, the apiserver a
CEL map to `oidc:<team>`. **Assignments only gate**: each platform instance has its own app (its
client ID the audience), *assignment required*, and `entra/apps` assigns the groups it grants,
so a member signs in as soon as they join one. Apps live there (`modules/entra-app`), so a rebuild keeps its client ID, and
each is consented for everyone, so no user may consent to anything. App roles are for
permissions an app defines itself, never team membership.

**Tenant policies are set by hand**, and `docs/entra.md` records them: the Azure CLI can't be
granted `Policy.*` or PIM's scopes, so `directory` checks what it can read of them.

AWS is ABAC: a permission set says what an entity can do, never who it is. `entra/aws` writes
the AWS app's claims and SCIM's schema, and assigns every group to it: provisioning's scope is
assigned users and groups, set by hand, so a group's members reach Identity Center and no one
else, and PIM pushes an activation promptly only for a group assigned. A filter keeps guests out
whatever group they're in. A group is assigned before anything scopes by it, since a sync
deletes a group out of scope from Identity Center, and its entitlements with it.

The organisation and its accounts are Platform's (`platform/aws/org`), made from the account
catalogue, which every layer reads for its accounts; what every account runs under - guardrails,
the trail, detection, the state bucket - is Security's (`security/aws/*`); Identity Center's sets
and assignments and its delegated administration (the Identity account) are Identity's.
**`platform/aws/baseline` is the account factory**: everything every member gets, through
bootstrap - its alias, EBS encryption, no default VPC, GitHub's OIDC provider, `TofuPlan`,
`OrgTofuApply` and `Activate`, `TofuApply` in the team tier, and `Operator` there and in the Sandbox OU's accounts. What may federate is the `Identity` SCP's, so no team
but Platform's takes part in vending. **A new account is two applies**: `org` makes it,
then `baseline` and `identity-center`, since a provider can't name an account the same plan
creates. Until `baseline` applies there it has no `TofuPlan`, so that first `baseline` apply is
by hand, as bootstrap: `homelab aws profiles` writes its `homelab-<account>-apply` once `org` has made it,
and `baseline` plans it as that too with `-var 'bootstrap=["<account>"]'`; until then the plan job skips the
account, and CI plans no `baseline`, but only in the run that adds it: an account CI has planned before must let it in, or the run fails. Then `identity-center`, and `homelab aws profiles` again for its `TofuPlan`. **What trusted identity
propagation carries from GitHub is set by hand**, as bootstrap, on the seed's provider and on each member's
after that first apply, since the provider can't: `aws iam update-open-id-connect-provider --context-provider
'{"SubjectSourceKey":"sub","SubjectTypeValue":"workload","KeyDefinitionList":[{"SourceKey":"actor_id"},{"SourceKey":"environment"},{"SourceKey":"job_workflow_ref"},{"SourceKey":"repository_id"},{"SourceKey":"run_attempt"},{"SourceKey":"run_id"}]}'`,
which replaces the whole mapping. Without it a run's session carries none of them, so the activation
gate, a release's activation and the state bucket refuse it. **OUs group accounts by their controls**,
as AWS's multi-account guidance has it: Security holds only Log Archive and Security Tooling;
Deployments holds release machinery (Tofu State, Artifact Signing, Approvals), whose SCP
admits no person but as `SecurityAudit`, the account's `TofuPlan` or `Activate`, a state role or bootstrap,
and which Identity Center's Administrator, Sandbox's alone, never reaches; Infrastructure holds Network and Identity; `Workloads/Prod` holds a team's workload
accounts (Artifact Distribution, Kubernetes). **An identity provider is the organisation's**:
`Identity`'s `ProvidersAreTheOrgs` lets only an activated run, or bootstrap for a new
account's first, make or change one, of an approved issuer (GitHub's, or a cluster's under
`oidc.titmuss.au/kubernetes/`), and `OnlyIAMFederation`
refuses every other way in - SAML, a Cognito identity pool, Roles Anywhere until the private CA,
an Identity Center account instance; a role's trust in one is its own. **An account trusts the clusters its catalogue
file lists** (`clusters`): `baseline` makes each one's provider there, and a role's own trust says which service accounts.
The `Federation` RCPs say only which issuers may be used where: GitHub's and our clusters' in the organisation, GitHub's
alone in Security and Deployments. A provider outlives its
cluster, since AWS reads the keys from the issuer, so only a new name needs an activation. **The seed (`security/aws/seed`) is what CI can't create**, applied
from a laptop alone: management's GitHub OIDC provider; management's `TofuPlan` and `OrgTofuApply`, the latter under
a boundary that leaves out IAM, Identity Center, EventBridge, SNS, every member, and anything that would
outlast its run (`NothingStanding`): inviting an account, or which services act across the
organisation and which member administers each, which `org` applies by hand;
`ManagementAdministrator`, for the seed, `org` and break-glass, and the standing `ManagementPlan` and
`ManagementActivate`, which may only assume management's `TofuPlan` and tag its `OrgTofuApply`; and `BudgetActions`, which attaches `Spent` to Sandbox at its budget. **The tripwires** (`security/aws/tripwires`, applied by hand after `logging`),
in Security Tooling beside the trail's log group, see every account at once, and read who's who
from the organisation as they run. They mail the alerts mailbox, which `Security Mailbox - Alerts` in
Security's vault names, on any change to the organisation,
management's IAM or Identity Center (but Entra's own provisioning, by SCIM from Entra's addresses, which Entra audits), the tripwires themselves, the trail, or a release-tier account; on any
use of bootstrap, which is break-glass, since nothing unattended assumes it; and on any root session in a
member (`AssumeRoot`), which only management may start. EC2 holding an account to the declarative policy,
daily in every region, and a function opening its own log stream, are none. Each waits five minutes on a queue, then mails once per origin - a person,
by trusted identity propagation, headed by any run they activated; a run, as its receipt; the broker's roles,
whose paths (`/release/`, `/broker/`) only a person makes in a release-tier account, as theirs; AWS services -
and anything else, bootstrap used by no person included, as an alert. A trail that delivers nothing for an hour is
an alarm too, since it looks like a quiet day. The `Tripwires` SCP leaves them to a
person, as `Release` does its account's. **Entra's own logs** (`security/azure/entra-logs`, applied by hand
under `az login`) go to a workspace in Azure's Management subscription for 90 days and to storage for a year,
each blob held its first 90 days by a locked time-based immutability policy, as the trail's are by
Object Lock; Entra keeps them 30 days itself. It mails the same mailbox on a sign-in no Conditional Access
policy applied to (an emergency account, or a gap) and on a change to the tenant's bounds; PIM mails its own activations. **Azure's budget** (`platform/azure/billing`, by hand too) mails it as well, and is
the billing profile's, seats included, since Cost Management leaves management groups out of a Microsoft Customer
Agreement. The trail is under Object Lock in `COMPLIANCE`, which no one
shortens, root included. It holds management events, and of data events only writes to the buckets OIDC issuers are
served from (`oidc-*`), since whoever writes there can be any identity they vouch for. **An activation opens a tier for one run attempt**: the org tier's is `OrgTofuApply`'s tags,
below; a release's is `images-release`'s, the same two (`activation-run`, `activation-attempt`),
which its boundary, `platform/aws/signing`'s and outside `/org/`, matches against the session's `run_id`
and `run_attempt` by TIP before it signs, so an untagged role signs nothing. The broker's executor writes
them, as `ReleaseActivate`, once your YubiKey has signed its statement of the run, which the run asks for
with its token and tag; or `homelab activate`, as bootstrap. Each first checks the run's tag: signed by your
own key, naming the run's commit, on `main`. The run removes them itself once every job that signs has ended, and promote's sign job its own.
**GitHub's settings are `security/github`'s, applied by hand alone** like the seed, since they're
the gates CI runs behind: rulesets on `main` (signed, linear, no force-push or deletion, ci.yml's
last job, which needs all its others, only you push) and on release tags (never moved or deleted, only you create), Actions'
permissions, and the environments, each limited to `main`. Its token administers this repository
alone, read ephemerally from `Break-glass`; nothing else holds Administration. A fork's pull
request runs only once approved, whoever opens it: set by hand until
integrations/terraform-provider-github#2108.
**Every layer is a Terramate stack** (`stack.tm.hcl`: what it runs `after`), and CI runs the
changed ones tagged `ci`, in Terramate's order (`terramate run --changed --tags ci`), on `main` since the last push whose run succeeded; a layer gets
the tag once CI can reach its providers, and the seed, the tripwires and `security/github` never do. `tofu.yml`
is two jobs: a plan, on a pull request from its own copy (`pull_request`) in no environment, which
every role it reaches trusts only by its `pull_request` subject and the file at a pull request's merge ref, and, but in Entra, which
matches no `actor_id`, only for your runs and Dependabot's (a fork's run gets no token), its policy read
from the base commit; and on `main` keeping each plan with changes; then an apply, on `main` and
skipped when there are none, of exactly those plans once the run is activated. Each job exchanges its
GitHub token, once, for every profile the stacks it runs name (`tofu/ci/needs`; every account for
`baseline`, which names them by key), straight to that account's role, and the plan job management's `TofuPlan` too (nothing
chains; `OrgTofuApply` for 90 minutes), then runs each stack's `plan` or `apply` script (`terramate
script run`): `tofu/scripts.tm.hcl`'s, or a variant from `tofu/ci/` a subtree imports; the
plan job checks every plan against `main`'s policy and lists the accounts its kept plans change
(`baseline`'s plan script writes its own, `tfplan.accounts`, from the slug keying each resource;
any other stack's are every `-apply` profile it names), and the apply job waits until
`OrgTofuApply` answers in each, printing only the run, before it touches anything: `homelab activate`
renders the run's plans artifact with your own `tofu` at its commit, and tags each account its `activate`
names once you agree, with the artifact's sha256 too (`activation-plans`), which the apply job ends the run
on unless it's its own: AWS can't see a plan, so only the run checks that it applies what you read. A later stack's
plan is made before an earlier one applies, so what an upstream apply changes reaches it on the
next run. Plans are printed and checked by conftest (`tofu/policy`: nothing lasting destroyed, `/org/Activate`,
the gate, `TofuPlan`, the state roles, and who may assume `OrgTofuApply`, what bounds it and what it holds unchanged,
all applied by hand; nothing public; no secret under a default key; every GitHub trust known at plan time, pinning its audience, who ran it, a subject
in one of the repository's environments, each by name, or a pull request's, and one workflow file at `main`, a tag, or
a pull request's merge ref for a pull request's), and each
policy a plan writes by Access Analyzer's `validate-policy` (`tofu/policy/validate`): an error
or a security warning refuses it unless `accepted.json` accepts that finding there, saying why. Tools are `mise.toml`'s, and so is
`TF_AWS_TAG_POLICY_COMPLIANCE`, so a plan fails on a resource missing a tag the organisation's
tag policies require; the apply job turns it off, since checking calls every account a stack names,
activated or not. No one may set a tag key starting `dp:` (`NoDataPerimeterTags`) until the
data perimeter's exemptions exist. **The data perimeter** is the `Identity perimeter` RCP, over the
services whose resource policies can grant outside (`perimeter_services`): only the organisation's
principals, and services only acting for it. And the `Data perimeter` SCP: no share outside, by RAM
or a service's own; a KMS grant only for an AWS resource; no unauthenticated function URL; no S3
write to a bucket outside the organisation; peering, endpoint services and private zone
associations only the platform's, as an activated run, or anyone's in Sandbox. **Data stays in
Australia**: the `Regions` SCP refuses anything outside `modules/regions` but services with no regional
home, those joining networks where they are (Direct Connect, Interconnect, Network Manager), and what
those need where they must be (`pinned`: us-east-1 for what's global, us-west-2 for Network Manager's
events). Only `SecurityAudit`, `TofuPlan`, bootstrap and an activated run reach further, to find and
remove what shouldn't be there. Bedrock's global inference is refused with the rest, since AWS
evaluates it in region `unspecified`, so only `au.*` profiles answer. Amazon Q answers in us-east-1,
and only in Sandbox may it read your resources (`q:PassRequest`). The AI opt-out policy keeps what
any of them see out of AWS's training.

**Sandbox is the lab**, as AWS's experimental OU: one person's Administrator, no organisation data,
and resources that don't last. Inside it the guardrails are looser - any region, peering and joining
networks, Amazon Q reading your resources - and the rest hold: `LaunchSmall`, no commitments, the trail,
no root. It reaches nothing of the organisation's outside itself (the `Sandbox` SCP, by
`aws:ResourceOrgPaths`, but reading what the organisation is), and nothing of the organisation's reaches
in but management (the `Sandbox` RCP); an exception is named in one of them. Its budget stops it: the
seed's budget action attaches `Spent`, which refuses everything, once a month's actual spend passes
the `Sandbox` budget, until you reverse it in Budgets; what's running keeps billing, so clean up then.

**An account's tier is in the catalogue, and decides who applies to it.** `team` (Network,
Artifact Distribution, Kubernetes): CI, in its owner's `tofu-apply-<team>` environment, as `TofuApply`, which
no person may assume. `org` (everything that sets or could loosen the bounds): `OrgTofuApply`
once activated, or bootstrap by hand, which is break-glass. `release` (Artifact Signing,
what signs what machines boot): a person alone, as bootstrap; CI plans its layers
(`tofu/ci/by-hand.tm.hcl`) and never applies them, though `baseline` is the org tier's there too.
**The release tier is fenced by who, not by path**: the seed's `Release` SCP, on each such account,
refuses every change to a key, to EventBridge, or to a role or managed policy but `baseline`'s under
`/org/`, to a session that doesn't name a person by trusted identity propagation (a run's, activated
or not, a service's, or one naming no one), but `images-release` removing its own activation, and the
broker's `/release/` roles writing an activation's two tags; and the
key's own policy administers it only for a person. **Approvals** is the broker's (Security's): its `Approvals`
SCP leaves its code, page, distribution and code signing to a person, and a team trusts it for an elevation
by a role of its own naming the executor's role, whose own policy assumes it only from the executor's code. Its code is a signed `broker/v<semver>` tag's
release, built reproducibly, which you check, rebuild and apply yourself (`docs/approvals.md`). Management's `OrgTofuApply` can't update, detach or delete the seed's policies, nor turn a
policy type off. **Every plan, a person's or
CI's, is `TofuPlan` in the account**, signed in to directly through account access manager, or
by the owner's `tofu-plan-<team>`, the org tier's `tofu-plan-org` or a pull request's run; management's is the seed's,
for `ManagementPlan` and `tofu-plan-org`. Only your runs (`actor_id`)
apply; yours and Dependabot's plan. **People hold standing read, never standing change**: the
owner team and `Administrators` (the platform's operators, across every team, whose passkeys
approve activations) get `TofuPlan` everywhere, and Administrator only in the Sandbox OU's
accounts, by its membership: the lab. The owner team holds `Runbook` in its team-tier accounts too: power,
console output, and snapshots it tags `managed-by = runbook` as it makes them and alone may delete. Whatever a set says, `Identity`'s `IdentityCenterReads` holds it to
reading outside Sandbox: each service a person reads is named in `guardrails` by its read verbs,
since `NotAction` takes no wildcard service, and anything else they read as `TofuPlan`; `Runbook`'s actions,
from `modules/runbook`, pass too. Anywhere else a person's change is code, a narrow role of
the team's own, `Operator` while elevated, or break-glass through bootstrap, which the tripwires mail. **An account is a
blast radius**: within the SCPs and RCPs a team may do what it likes in its own. `Organisation` refuses
every member a commitment (reservations, Savings Plans, capacity blocks, Marketplace, domain
registration, support plans), which management buys for all of them, and anyone, a person or not,
launching or starting any instance but burstable or flex (`instance_types`); and anyone but bootstrap disabling or deleting
the trail's or state's key, moving their aliases, or writing any key policy past KMS's lockout check,
since Object Lock keeps objects, not the key they're read with. A family beyond those, metal for CI, will be a
launcher, a role under `/org/launchers/` that `baseline` makes where an account's catalogue entry asks, exempted by its
path, since only an activated run or bootstrap makes one there. Its roles,
`TofuApply` included, carry `/org/tenant-boundary`, which `baseline` makes in each team-tier account
and which allows everything but escaping it: IAM makes or changes a role only under it, and nothing
removes it, so a team's role may be wider than `TofuApply` but never outlasts it unbounded. `TofuApply`
itself holds `ReadOnlyAccess` and `/org/tofu-apply`, the same in every account: everything but the
organisation's services (`withheld`), and of IAM only what a team's own roles need. The plan job also checks a
stack applying to one against `tofu/policy/tenant.rego`: each role bounded, nothing allowing
everything or by `NotAction`, no trust in management. A person reaches what it does as `Operator`, the same policies under
the same boundary, while PIM elevates the owner's operators, so a repair by hand needs no more than a merge has;
bootstrap stays break-glass.
It reads contents too, as drift and ephemeral values need: what a plan sees is scoped by who
may assume it, never by action. A layer picks its profile by `terraform.applying`
(`homelab-<account>-plan` or `-apply`, the tier's role in CI and bootstrap by hand), which the backend can't, so a plan
shares its team's state role and the state bucket refuses a state write from any run but a `tofu-apply-*`
environment's, by trusted identity propagation, which also has the bucket and its key refuse any session
naming no one. `modules/tofu-plan` defines it once, for `baseline` and the seed. **A role or policy the organisation depends on is under `/org/`**, which
`Fixed roles` lets only bootstrap and `OrgTofuApply` change, and Identity Center's, under `aws-reserved/`, no one but its
service-linked role, since the guardrails exempt a set by that path; a team owns every other path in its account. **What a pull request's run reaches only bootstrap changes**: `TofuPlan` and the state roles, or one
activated run could hand its access to every pull request after it. The `Federation` RCP lets GitHub's
tokens federate only from this repository's workflows at `main` or a tag, or at a pull request's merge
ref to assume those alone, whatever environment a job names, since naming one makes it.
**`OrgTofuApply` holds nothing but for the run its role's tags name**: it is `AdministratorAccess`
under `/org/activated-run`, which denies everything unless the tags (`activation-run`,
`activation-attempt`) match the session's `run_id` and `run_attempt` by trusted identity
propagation, and could gate any other role the same way. `Activate`, which account access manager
hands `Administrators`, alone writes them: `Fixed roles` lets only bootstrap change `Activate` or
the gate, detach it from `OrgTofuApply`, or tag `OrgTofuApply` otherwise, by any key, since a
condition key's name ignores case, and the plan job refuses CI changing either. **An activation
lasts its run**: the apply job removes the tags as it ends, however it ended, since `Fixed roles` lets
`OrgTofuApply` untag itself, which only disarms it. Nothing can check that a run an activation names
exists, so the tripwires' mail shows it; and any Administrator can untag a run mid-apply, which one operator accepts. Management's is the
seed's, under a boundary without `Bootstrap` or any IAM change but clearing its own activation, and `ManagementActivate` tags it. The Deployments SCP refuses Identity Center's sets but
`SecurityAudit`, and, by the issuer trusted identity propagation gives, any person but as
`TofuPlan`, `Activate`, a state role or bootstrap: the second catches a role account access manager hands out,
the first holds without propagation.

**Account access manager hands people the roles CI uses**: its application is management's
(`org`), administered from Identity, and `identity-center` entitles `TofuPlan` in each member to
its owner team and `Administrators`, `Activate` in each to `Administrators`, each team's state
role to the team, `Operator` in the team tier and the Sandbox OU's accounts to the owner's `<Team> AWS Operators`, and whatever a team
asks for under `roles` in its tenancy file: a role of its own, in an account it owns, trusting
`modules/account-access/trust`'s statement (`octodns`, Network's). The trust is the owner's consent
and the entitlement Identity's, since the `Identity` SCP lets only Identity's bootstrap or an activated run change who
may be what, so no policy lists the roles; bootstrap's own trust, which no one changes, `/org/` and
the Deployments SCP keep the organisation's own out of reach. A person reaches them through
its portal, or the CLI: `homelab aws profiles` writes a profile per role, whose `credential_process`
fetches it from AAM's runtime API with the `homelab` sso-session's token, so one `aws sso login`
serves every role, and no profile chains. That's `aws_credentials.py`, standard library only, which
`profiles` copies out of the repository and runs with `python -I`, so no dependency runs with the token. The guardrails deny `aws login`, whose sessions refresh
without asking AAM, so outlive revoking. A role it hands out trusts it by `aws:SourceArn`, with
`sts:TagSession`, since it tags each session with any `AccessControl` claim Entra sends; a session
tag outranks a role's, so a state role's policy names its team.
Simplified trusted identity propagation is on, so every person's session names them
(`aws:OriginIdentity/Issuer` the instance, `SubjectType` `user`) through every role it chains to,
bootstrap's included. **Elevation is PIM for Groups, a platform at a time**: a team has a `<Team> <Platform> Operators`
group beside its own for each platform it has something to elevate to (`modules/tenancy` reads which from the
account catalogue and the cluster files), which no one is a member of but for an hour, by an activation behind the `Elevation` authentication
context (a YubiKey, every time). The team's own group is eligible, so its members are, by hand, like PIM's
settings, which the Azure CLI can't reach. Only the AWS ones are assigned to the AWS app, so SCIM carries an activation to Identity Center in minutes, and an early end may wait 40.
Revoking an entitlement stops the next fetch, but credentials already
fetched last their hour: revoke the role's sessions too.
In Proxmox a team holds `Runbook` on its pool (power and snapshots, no console), its Proxmox operators
what its tofu identity has, Platform's the cell, and `Administrators` only read; Proxmox reads groups
at sign-in alone and renews its ticket, so an elevation there lasts until the next sign-in.
In a Kubernetes cluster a team reads its namespaces and its Kubernetes operators change them, Platform's the cluster; the rights are the cluster's own RBAC,
and a token names its groups until it runs out, about an hour after the sign-in.

The three states apply in order, by blast radius: `directory`, `aws`, `apps`, each reading the
others by name. **Nothing unattended applies them** (assignments need
`AppRoleAssignment.ReadWrite.All`); they run under an admin's `az login`. **CI only plans them**,
by `tofu/ci/private-by-hand.tm.hcl`, as `directory`'s `Homelab Tofu Plan`: federated from
`tofu.yml` as `TofuPlan` is, but for `actor_id`, which Entra can't match, and holding Global
Reader, since an app reads a claims policy only with a write permission, and
`Synchronization.Read.All`, for provisioning, which Global Reader doesn't reach. Their plans name
people and logs are public, so CI shows only how much would change and which checks fail, and
keeps no plan. `azuread` for what it
types, `microsoft/msgraph` for the gaps - not azapi, which reaches only ARM.
