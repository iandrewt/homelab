# Approvals

The approvals broker is Security's, in the Approvals account: what a release, or any elevation a
team trusts it for, waits on until you approve it with a YubiKey. A request comes from a run's OIDC
token; the broker checks it, mails you a link, and the page there shows the exact statement your
key signs. Once you've approved, the executor does the one thing the request asked for, until a
deadline. Its code is [`broker/`](../broker), in Go; its infrastructure is
[`tofu/security/aws/approvals`](../tofu/security/aws/approvals), applied by hand.

## Enrolling a key

A key is registered to the broker's RP ID, its distribution's name: rebuilding the distribution
means enrolling every key again. Each key needs a FIDO2 PIN (`fido2-token -S <device>`), and is
named for itself, never for a person:

```sh
cd broker
printf '%s\n' "$(head -c32 /dev/urandom | base64)" <rp_id> approvals "$(head -c32 /dev/urandom | base64)" \
  | fido2-cred -M -t pin=true <device> | go run ./cmd/enrol yubikey-c
```

`enrol` refuses a credential for another RP, made without the PIN, or one that could sync. Its
output goes into `approvers` in [`rules.json`](../broker/rules/rules.json), which reaches the broker
with its next release.

## Releasing

A release is a signed tag, `broker/v<semver>`, on `main`. `broker.yml` builds it with
[`build.sh`](../broker/build.sh), Go's own toolchain at `go.mod`'s version, so the same commit
builds the same zips anywhere, and publishes `front.zip`, `executor.zip` and `release.json`, their
digests, each carrying the workflow's build provenance, and each zip's CycloneDX SBOM, read from its
binary and attested to the zip.

## Deploying

Nothing deploys a release but you. From the repository's root, fetch it and check its tag and
provenance:

```sh
tag=broker/v0.1.0
release=tofu/security/aws/approvals/.release
git fetch --tags && git verify-tag "$tag"
gh release download "$tag" --repo iandrewt/homelab --dir "$release" --clobber
for file in front.zip executor.zip release.json front.cdx.json executor.cdx.json; do
  gh attestation verify "$release/$file" --repo iandrewt/homelab \
    --signer-workflow iandrewt/homelab/.github/workflows/broker.yml --source-ref "refs/tags/$tag"
done
```

Then build it again from the tag yourself, which must give the same digests:

```sh
git worktree add --detach ../broker-check "$tag"
../broker-check/broker/build.sh "${tag#broker/}" ../broker-check/out
for file in release.json front.cdx.json executor.cdx.json; do cmp "../broker-check/out/$file" "$release/$file"; done
git worktree remove --force ../broker-check
```

And apply it:

```sh
mv "$release/release.json" tofu/security/aws/approvals/
tofu -chdir=tofu/security/aws/approvals apply
```

`release.json` is committed: it's what's deployed. The layer uploads the zips it pins, has Signer
sign them, and Lambda refuses code its profile didn't sign. Until a `release.json` exists, the layer
makes everything but the functions, and the distribution has no `/api/*`: that first pass is what
makes the RP ID the keys enrol to, and confirms the mailbox.

## Trusting it

A team trusts the broker with a role of its own that trusts the executor's role and allows only what
the elevation needs; `ReleaseActivate`, in `platform/aws/signing`, is the first. The executor's own
policy assumes such a role only from the executor's code (`lambda:SourceFunctionArn`), which a trust
policy can't check, and only a person may make a function in Approvals. It's applied after the broker's functions exist, since IAM
refuses a trust in a role that doesn't.
