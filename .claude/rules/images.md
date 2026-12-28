---
paths:
  - "images/**"
  - "tools/src/homelab/image/**"
  - "tools/src/homelab/bootstrap/pi.py"
  - ".github/workflows/images.yml"
  - ".github/workflows/images-test.yml"
  - ".github/workflows/bake.yml"
  - ".github/actions/images/**"
  - ".github/workflows/pins.yml"
  - "ansible/tests/**"
  - "docs/images.md"
---

# Images

**`images/` is one mkosi project**: the distribution in `mkosi.conf.d/<distribution>/`,
each family (`debian-13`, `ymir`) and target (`vm`, `raspi3`) a profile in `mkosi.profiles/`, and an
image a pair of them, its family first, which a `mkosi.conf.d` file matching both names; `images.toml` holds only what
mkosi has no setting for. **Every package a build takes is Debian's snapshot's** (`Snapshot=` in
`mkosi.conf.d/debian/`, a bake input), the tools tree's too; a source mkosi doesn't make (ymir's forky,
the bake's apt while the baseline runs) is rewritten to the snapshot, or refused, since apt falls back to
the live archive without a word. `pins.yml` bumps it weekly in a PR, the lock with it, and the kernel is the bake's, so it moves with the snapshot. **A distribution is baked once per architecture**: the `bake` profile,
booted by `mkosi vm` with a login its credentials make, `baseline.yml` run against it with no
NetBox or 1Password loaded, then sealed into a tar every image takes as `BaseTrees=`. CI caches it
by its inputs: no job that builds can sign. A family and
target lay themselves over it with mkosi alone, adding what CIS doesn't touch or taking away what
they don't want, and run no Ansible of their own. A mutable image is a tree laid out on its
target's disk; **ymir** is laid out as a signed image: a UKI, `/usr` on erofs under verity, its
`/etc` a confext in `/usr` under the machine's own, updated A/B by sysupdate, with systemd from
forky. Whatever systemd reads before tmpfiles restores `/etc` on first boot moves to `/usr`;
`homelab image test` checks the first boot is hardened as the second is. **On a Pi** (`ymir-raspi3`) its
firmware loads U-Boot, from experimental since boot counting renames a file and 2025.07 is the first
whose EFI can, and U-Boot's EFI loads systemd-boot: no TPM so nothing encrypted, no Secure Boot, its
initrd's modules listed so two UKIs fit the ESP, its console the mini UART. `card.py` lays a card out
whole before first boot from the image's own repart definitions, as `bootstrap pi` does, so nothing
repartitions it; its test boots qemu's raspi3b, which has no network, and reads its checks off the
console, as the extension test does with each extension laid in its `/var`, so no playbook runs there.

**A workload on ymir is a system extension**, on a cadence of its own: a profile in `mkosi.profiles/`
with the `sysext` one, built `Overlay=yes` over the image's tree (`--format directory`, no boot chain),
so it holds only what it adds, named in `extensions.toml`. A vendor's train has no snapshot, so its
source is let through only signed by a key in `images/vendors/`; a program with no packages is taken from
its project's container image (`release` in `extensions.toml`), locked by digest once cosign finds the identity
named there signed it. **`extensions.lock` is what each was
last released from**, per image: what apt adds over the tree, every bundled package at its version and
its file's hash, and its own files'. Only a moved lock rebuilds one, at upstream's version and a count (`5.4.9-2`, as
Arch's pkgrel): the base's libraries move with the base, under Debian's ABI and the release file's
`VERSION_ID`, but a bundled one is a copy. A build refuses a lock that no longer resolves, and an
extension that installs anything else; CI checks the lock on every change, and `pins.yml` locks a
vendor's release again daily in a PR, each image on a runner of its architecture. What a package's scripts write in `/etc` and `/var` is gone: its users
and their groups become `sysusers.d`, the directories its packages hold in `/var` tmpfiles, and its
enablement and configuration are the machine's. It may hold a role's own files (`files` in
`extensions.toml`), the anycast loop and the resolvers' health check, which a package-managed host
takes from the role. Each is a disabled
sysupdate component in ymir, which a machine enables, so a new extension reaches machines with the
image's next release; ymir merges only images db's key signed. A newer one, like a newer image, is taken by
sysupdate's reboot, never by a live refresh. **An update is kept once the host does its job**
(`host_upgrade_check`, a resolver's what anycast-check asks), by `health-check` before
`boot-complete.target`: everything new has one try, so a failing boot renames what it tried with none left
and reboots into what came before, but for an extension in a boot with no route, which none makes. Nothing
reboots into an update before the clock is set (`chrony-wait`, which the resolvers' services wait for too) and the boot
assessed, nor into one without its boot entry, which sysupdate writes last: `pending` counts a partial install. Nor is one installed before then, since the verdict keeps every extension with a try left. Hosts are staggered by channel, never by a window: hugin follows
`canary` and ratatoskr `stable`, so a promotion is a release a resolver has served on. Extensions can't
merge in the initrd: `/var` isn't mounted there, so `systemd-sysext-activate` asks again for what they enable.

**`bootstrap pi` writes a card**: the newest `ymir-arm64-raspi3` in a channel (`IMAGES_UPDATE_URL`'s), its
signed sums checked against `images/secure-boot/updates.pgp` by fingerprint, laid out by `card.py` at the
card's size with the hybrid MBR the Pi's boot ROM reads, its identity as ESP credentials: a machine ID from
the board's serial in NetBox (a reflash keeps it, a new board is a new machine), the hostname, the key, and
networkd's own unit, a resolver's gateways its resolvers.

**`images-test.yml` tests and `images.yml` releases**, which only a tag starts: the broker and the AWS roles
trust that workflow by name, so what signs or publishes stays in it. What they share is `bake.yml` and the
`images` action, which holds the caches' keys and is used as `$/.github/actions/images`, since only that form
can be in `actions.lock`. `images-test.yml`'s plan reads what an image is made from off its
own `paths`, less what only extensions and roles read. `main` only bakes, since what lands there is what its PR
tested, and a PR or a tag restores no caches but its own and `main`'s; a bot's PR runs once you approve its
workflows. Each role's playbook is a job, since one VM can't hold them all: two serve port 80.

**A family is released by a signed tag**, `image/<family>/<YYYY.MM.N>` on `main`, which `images.yml`
checks first: it builds and tests every image of the family at that commit, all or none, and publishes them as
one GitHub release with their package manifests and `SHA256SUMS`, every file it names carrying the workflow's
build provenance (`actions/attest`; `docs/images.md` says how to check one), and the sums signed by the release
key, a mutable family's included, so every release was approved. A request's subject is what it's for: an image,
an extension over one (`<image>.<extension>`), either's stable (`<subject>.stable`), or `release`, the GitHub release's sums; each sign job signs exactly
the plan's subjects, and a job's requests go up re-rooted under theirs, since a family's extensions share an image's
cache. An image-based one is signed by the release key,
`alias/images` in KMS, which only `images-release` may sign with: from `image-release`, or
`extension-release` for an extension, once the broker tags it with the run's attempt, which its boundary
checks: the first signing job of an attempt asks it, mailing you a page whose statement your YubiKey signs
(`docs/approvals.md`), and `homelab activate <run>` still does it by hand.
Each signing job waits for it before it takes credentials, and `deactivate` removes the tags
once they've all ended. **What signs only signs**: a build (`--sign release`) leaves `request-<n>.json`, the
digests each signature covers; a sign job, inline bash in `images.yml`, checks it with `jq` and signs each by
`aws kms sign --message-type DIGEST`; and `homelab image assemble` joins the answers with systemd's own tools
from the tools tree, asking for the next round's, since each signature covers the last. The sums' signature is
an OpenPGP packet `openpgp.py` writes around the digest. `--sign test` signs with a key made for the build. The key and role are in the Artifact Signing account (`platform/aws/signing`), the release tier, which only a
person changes, as bootstrap: no one who administers Platform, and no run, can make themselves the signer; it only signs, and
`images-publish` writes the update bucket, in Artifact Distribution (`platform/aws/images`), as the
profile `publish` names, staged (`--stage`) to be signed and refused if the channel moved since. db trusts
the key by `images/secure-boot/db.crt`, issued by KEK (`homelab image db`). A release's test boots only
what it publishes: the A/B update and rejection checks run on a test-keyed build alone, so the key signs
nothing that isn't published. Its release publishes its update files and its disk (a qcow2, or a card's raw image as
`.raw.xz`) to the `canary` channel
of the update bucket (`homelab image publish`), which a site's image library pins from `stable`,
behind CloudFront on the Free flat-rate plan, whose WAF admits every site's public aggregates from NetBox.
**Promoting to `stable` is the release run's last job**, in `image-promote` or `extension-promote`: you
approve its deployment once canary has served, and it writes stable by the sums `sign-sums` signed with canary's
(subject `<subject>.stable`, kept 31 days as the artifact `stable-<subject>`), so a release takes one touch. Only where stable has moved
since does `promote` stage it again and ask the broker, since those sums would drop what it gained. The key, role, bucket and update URL are `images.yml`'s constants, and a release ships the
keyring its updates are checked by, `updates.pgp`. Each channel keeps five versions, its `SHA256SUMS`
checked against the release key before anything's added. **An extension is released alike**, by
`extension/<family>/<YYYY.MM.N>`, every extension over the family whose locked version no extension release
on GitHub has an asset for (`<extension>-<version>-<image>.raw`), each at that version, tested on the family's
newest release, into `<image>/extensions/<extension>/{canary,stable}/`; one approval releases the set, and one
promotes it. **A release on GitHub is a pre-release while a channel holds it in canary**, a release once
stable has it, and never Latest, which the repository's families and the broker would share.
