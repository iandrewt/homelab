# Entra's hand-set policies

Entra's tenant policies are set by hand: writing them takes `Policy.*` and PIM scopes the Azure
CLI can't be granted, and `tofu/identity/entra/*` runs under `az login`. This page is what they
are. Change one here in the same change as in the admin center.

## Sign-in

**Security Defaults are off**: Conditional Access replaces them.

**Passkeys (FIDO2)** are the one phishing-resistant method, under one profile:

| Setting | Value |
| --- | --- |
| Passkey types | device-bound only |
| Enforce attestation | yes, which Entra checks only at registration |
| Key restrictions | allow these models alone |

| Model | AAGUID |
| --- | --- |
| YubiKey 5 Series with NFC, firmware 5.2 and 5.4 | `2fc0579f-8113-47ea-b116-bb5a8db9202a` |
| YubiKey 5 Series with NFC, firmware 5.8, consumer profile | `f4ce5fc0-57d3-46f5-a736-efb7d5bc63b5` |
| YubiKey 5 Series, firmware 5.2 and 5.4 | `ee882879-721c-4913-9775-3dfcce97072a` |
| Microsoft Authenticator, iOS | `90a3ccdf-635c-4729-a248-9b709135078f` |
| Microsoft Authenticator, Android | `de1e552d-db1d-4423-a619-566b625cdc84` |

A new key model is added to the profile and to the `YubiKey` strength before it's registered.
Microsoft's list of the models it can attest is
[concept-fido2-hardware-vendor](https://learn.microsoft.com/entra/identity/authentication/concept-fido2-hardware-vendor).

**Temporary Access Pass** is on, one-time use: how someone registers a first passkey, or recovers
from a lost one.

**Authentication strengths**, custom:

| Strength | Allows |
| --- | --- |
| `YubiKey` | a passkey, restricted to the YubiKey models above |
| `Bootstrap and Recovery` | a Temporary Access Pass (one-time), or any passkey |

**Authentication context** `c1`, `Elevation`: what PIM asks for on activation.

## Conditional Access

Every policy excludes the emergency-access accounts. Those that exclude guests exclude every guest
and external user type, which `Require guests to use MFA` covers instead.

| Policy | Users | Target | Grant |
| --- | --- | --- | --- |
| Require phishing-resistant multifactor authentication | all; no guests | all resources | Phishing-resistant MFA |
| Require YubiKey to log into AWS | all | AWS IAM Identity Center | `YubiKey`, sign-in frequency every time |
| Elevation | all | context `Elevation` | `YubiKey`, sign-in frequency every time |
| Require YubiKey to register security information | `Administrators`; no guests | register security information | `YubiKey` |
| Register security information | all but `Administrators`; no guests | register security information | `Bootstrap and Recovery` |
| Require guests to use MFA | every guest and external user type | all resources | Multifactor authentication |
| Require multi-factor authentication for risky sign-ins | all; no guests | all resources, at medium or high sign-in risk | Phishing-resistant MFA, sign-in frequency every time |
| Require risk remediation for high-risk users | all; no guests | all resources, at high user risk | risk remediation, with Phishing-resistant MFA, sign-in frequency every time |
| Block legacy authentication | all | all resources, from Exchange ActiveSync and other clients | block |
| Block device code flow and authentication transfer | all | all resources, by either flow | block |

The two risk policies need Entra ID P2, and stay separate: one policy with both conditions applies
only when both are met. A guest's user risk is their home tenant's to remediate.

Registering a method takes the strength of the policy aimed at registering, in preference to an
all-resources one, so `Bootstrap and Recovery` is what lets someone without a passkey register
one.

### Recommendations set aside

| Recommendation | Why |
| --- | --- |
| Require MFA for administrative roles | it counts the emergency-access accounts, which are excluded on purpose and sign in with passkeys |
| Enable self-service password reset | a weaker way in than a passkey; a Temporary Access Pass is the recovery |
| Protect against insider risk | its signal comes from Microsoft Purview, which the tenant doesn't have |

## Elevation

PIM for Groups, on each `<Team> <Platform> Operators` group, for the Member role. `entra/directory` makes
one where a team has something on that platform to elevate to, so a new one needs these by hand:

| Setting | Value |
| --- | --- |
| Activation's maximum duration | 1 hour |
| On activation, require | the `Elevation` authentication context |
| Require justification | yes |
| Require approval | no |
| Eligible assignments | permanent: the team's own group, `<Team>`, and no one directly |
| Active assignments | none |

So a team's members are its operators: joining or leaving `<Team>` is the only change, and a
member activates for themselves alone.

## Groups

**The groups `tofu/identity/entra/*` makes have no owners.** An owner changes a group's members
around PIM, and a team's membership is its elevation. The provider makes its caller the owner of
each group it creates, and Entra refuses to remove a group's last user owner, in the portal or
alone through Graph; two removed in one request race past it. So once a group exists:

1. Create a disabled, unlicensed cloud-only user, and add it as the group's second owner.
2. Delete both owners in one `POST /beta/$batch`, two `DELETE /groups/{id}/owners/{owner}/$ref`.
3. List the owners through `beta` (`v1.0` omits service principals) and repeat until there are
   none, adding back a second user owner if one survived.
4. Delete the user, then delete it again from `directory/deletedItems`.

## AWS IAM Identity Center's app

Its SAML signing certificate and its SCIM token are set by hand, and its provisioning scope is
**Sync only assigned users and groups**. `entra/aws` assigns the groups and writes the rest.

## Emergency access

Two cloud-only Global Administrators on the tenant's `onmicrosoft.com` domain, permanently active,
unlicensed, and excluded from every Conditional Access policy. Each signs in with passkeys on
YubiKeys kept apart from the everyday ones, and with nothing that depends on a phone. Sign in to
each at least every 90 days.
