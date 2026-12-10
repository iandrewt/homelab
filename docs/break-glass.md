# Break-glass in AWS

Every change to an account is Tofu's, through CI. This page is for when that path is broken: a
member locked out of its roles, a resource policy nobody can edit, or Identity Center or Entra
down. Each path starts in management, and the tripwires mail each step to the management
mailbox, as an alert where no person is named.

| Situation | Path | Mailed as |
| --- | --- | --- |
| Identity Center works | `ManagementAdministrator`, then bootstrap in the member | yours, assuming bootstrap |
| a task only root can do | management's root, then a root session in the member | root's, then `AssumeRoot` |
| Identity Center or Entra is down | management's root, then a break-glass user, then bootstrap | root's, then bootstrap by no person |

Bootstrap is `OrganizationAccountAccessRole`, which every member has and which trusts only
management.

## Identity Center works

Sign in to the access portal as `ManagementAdministrator`, then switch role to
`OrganizationAccountAccessRole` in the member. Locally, that's a profile with
`role_arn = arn:aws:iam::<member>:role/OrganizationAccountAccessRole` and
`source_profile` your `ManagementAdministrator` profile.

## A task only root can do

Unlocking an S3 bucket or SQS queue whose policy refuses everyone, or auditing, resetting or
deleting a member's root credentials. Nobody signs in as a member's root: management starts a
short root session in the member, limited to one task.

1. Sign in to management as root, with the YubiKey.
2. In IAM, **Root access management**, choose the member and **Take privileged action**, then
   the task.

Only management can do this: no account is IAM's delegated administrator.

## Identity Center or Entra is down

Root can't assume a role, so root makes a user that can, and deletes it after.

1. Sign in to management as root, with the YubiKey.
2. In IAM, create a user `break-glass` with console access and no access keys, and register the
   YubiKey as its MFA device.
3. Give it one inline policy:

   ```json
   { "Version": "2012-10-17", "Statement": [{
     "Effect": "Allow",
     "Action": "sts:AssumeRole",
     "Resource": "arn:aws:iam::*:role/OrganizationAccountAccessRole",
     "Condition": { "Bool": { "aws:MultiFactorAuthPresent": "true" } }
   }] }
   ```

4. Sign out, sign in as `break-glass` with the YubiKey, and switch role to
   `OrganizationAccountAccessRole` in the member.
5. When done, delete the user and its MFA device, as root.

A session through the user names no one, so the state bucket and its key refuse it, as they refuse
any session without a person or a run behind it. Fix the access path first.

Fixing Identity Center itself is management's: as root, or as the user with a wider policy.

## The drill

Once, and after anything here changes, in Sandbox:

- the root path: **Take privileged action** on Sandbox, auditing its root credentials, which
  changes nothing;
- the user: make it, switch to bootstrap in Sandbox, list something, and delete it.

Each mail should arrive: `root` for the first, `iam` for the user's creation and deletion.
