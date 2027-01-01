---
paths:
  - "kubernetes/**"
  - "tofu/platform/kubernetes/**"
  - "tofu/modules/talos-cluster/**"
  - "tofu/modules/fleet-bootstrap/**"
  - "tools/src/homelab/fleet.py"
---

# Kubernetes

A cluster is Talos in one region, across its Proxmox cells and its metal, named
`<region>-k8s-<purpose>` (`au1-k8s-shared`). One layer builds every one, `tofu/platform/kubernetes`, a
workspace and a data file (`clusters/<name>.yaml`) each, through `talos-cluster` and
`fleet-bootstrap`. VMs are the data file's; **metal is NetBox's**: a device in the
virtualization cluster is a node, its interfaces named as Talos names its links. A node class's
**lifecycle**: `permanent` seals volumes to the TPM, so the layer refuses metal NetBox doesn't
record with `secure_boot` and `tpm`; `transient` keys them to the node and is tainted
`node.homelab.io/lifecycle=transient:NoSchedule`.

**Every upgrade has one owner**: Talos is `talos_machine.image`, Kubernetes
`talos_cluster.kubernetes_version`, and Cilium, Proxmox CCM and Flux their HelmReleases. Talos
runs `cni: none` and no kube-proxy. Tofu installs those charts exactly once, through
flux-operator-bootstrap's Job, from the files Flux reads - never `helm_release`. Talos CCM is
Talos's: an inline manifest rendered by `helm_template`, since `talos_cluster`'s health checks
wait on the kubelet certificates it approves.

**A cluster's service account tokens are AWS's to check**, at `https://oidc.titmuss.au/kubernetes/<name>`: its layer reads the
public keys from the API and publishes them (`issuer.tf`, as `cluster-keys` in the `Kubernetes` account), and a destroy
takes them away. Network serves them (`network/aws/oidc`). Which accounts trust a cluster is each account's, in its
catalogue file.

**A team's namespace is a line in the cluster's file** (`namespaces`, [docs/namespaces.md](../../docs/namespaces.md)), and the `namespaces`
component makes it, `homelab.io/team` label, quota, rights and all: nothing else makes one with a team's label. **What a team can't undo is
cluster-wide**: the policy that lets nothing in or out, and what the file lets past the edge. `components/admission` refuses a team's own policy unless
every rule names pods, by labels that aren't Cilium's: `reserved:` ones, and the cluster's, select the internet too. The component's inputs may hold no
null, which crashes flux-operator.

**Flux is a cluster admin, so in a team's namespace admission holds it to the namespace's account, `flux`.** Its own lockdown
(`multitenant`) would need an admin's account beside every one of Platform's releases. It deploys `kubernetes/teams/<team>/<namespace>/` with the
`namespace-operator` role, which the team's `<Team> Kubernetes Operators` have too, for as long as PIM gives it them. That role takes nothing that acts
with more rights than its holder: no `Kustomization`, `SecretStore` or `EndpointSlice`. A new kind that teams use is added there and to `namespace-view`.
Everyone else only reads, never Secrets, but Platform's operators, who administer.
**Only Platform has `exec`.** A team's operators get `kubectl debug` and port-forwarding (`namespace-debugger`, which `flux` isn't given), and
`database-debugging` keeps both out of a database's pods, which it finds from the `Cluster`'s status: a connection to a pod shows admission only its name.

**A cluster's secrets are in Parameter Store**, in the `Kubernetes` account at `/<cluster>/<team>/<name>`: a team's are read by its
namespaces, and Platform's by those the cluster file's `secrets` lists, each by a service account named `secrets-reader` there.
`platform/aws/kubernetes` makes a reader role per cluster and team and a `secrets-writer-<team>` for the team's own layers.
Each is a `SecureString` under `alias/cluster-secrets`, which `TofuPlan` can't decrypt, so a layer CI plans can write one only
with `-refresh=false`. That's a secret's only home, unless something outside the cluster still reads it from 1Password: the item is then the
original, and the layer copies it. Whoever can run a pod in one of a team's namespaces reads all the team's.

**External Secrets reads them, and holds no right of its own to**: it can't mint a token for any service account until a
`Role` in the namespace names `secrets-reader`. A team's namespace is made with that account, the `Role` and a `SecretStore` named `team`; a
component has its own, as `components/issuers` does. The cluster-wide kinds are off. Platform's
secrets for a cluster are written by the cluster's own layer (`secrets.tf`).

**The private CA's roots are one `ClusterTrustBundle`, `private-ca`**, which any pod mounts from a projected volume, so no namespace
holds a copy but where an API takes only its own: an issuer's `caBundle`, and the `Secret` Barman reads. A mounted bundle
follows a change within two minutes, but most programs read it only at start, so Platform's carry its hash as an annotation.

**Platform's services run on the control planes, and nothing of a tenant's does.** A component that isn't a DaemonSet
tolerates the control plane's taint, and one whose token could take over the cluster selects those nodes. It asks for the
memory it uses, has `system-cluster-critical` priority, and runs two of a webhook, with a disruption budget, and one of a
controller. Its service account token is a projected volume, never automounted, so a sidecar doesn't get it, and asked for
for 3600 seconds: Kubernetes makes the usual 3607 last a year. Its root is
read-only, with an `emptyDir` where it writes. It has whatever probes its chart offers, and none that asks after something
outside the pod, which would restart it for another's fault.

**Every namespace has a Pod Security level, a `default` account with no token, and a quota.** A component's are its
`namespace.yaml`, and each of its containers has a memory limit, which the quota needs. The quota has room for a rollout to
run every pod twice, and in a DaemonSet's namespace for more nodes than there are, or a new node goes without. The
namespaces Kubernetes, Cilium and Flux make are `components/system-namespaces`', where nothing may run in `default`; the level of Flux's own is its `FluxInstance`'s.
`kube-system` alone has no quota, since it could keep the CNI off a node.

**`components/admission` refuses what breaks that**, by namespace. No pod may have a token automounted or a writable root,
but in `kube-system` and the bootstrap's; a pod that can't do without the second says why in its `homelab.io/writable-root`
annotation. Outside Platform's, none may tolerate the control planes' taint or name its node. A namespace is
Platform's by its `homelab.io/team: platform` label, so a new component's needs it. `kubectl debug node` makes its pod in
`kube-system` (`-n`), since `default` is held to both.

**A component's namespace lets nothing in or out but what its `network-policy.yaml` names**, in Cilium's own policies: the
API server is an entity, and what's outside the cluster a DNS name, so DNS goes through Cilium's proxy. What an issuer needs
is beside the issuer. The webhooks admit the API server alone. In `kube-system` each policy names its pods (CoreDNS, the
descheduler, Hubble's relay), since the rest are on the host network, which only the host firewall holds.

**An app is reached through a Gateway of Platform's, by its team's own objects.** `components/gateway` has `home`, for what
households' devices reach, named after its pool, and one for each namespace with `gateway: true` in the cluster's file, for what
people reach over WARP. A pool gives each an address per family: nothing states one, since a Service may take any that's free. A
Gateway's class is a component before it (`gateway-class`), or Cilium could make its Service by the defaults.
**A namespace's Gateway is for the cluster's connectors alone**: its address is in no advertisement, and its class takes
connections only from pods, since a neighbour on the nodes' network could route to it through one. Cilium holds a Gateway's client to what it may
reach *behind* the Gateway, and answers 403: a policy for a client names the apps' pods, never the Gateway. Nothing is on port 80,
where a redirect would come after a client had sent its token. A Gateway doesn't keep its apps apart by name, since Cilium routes by
the Host header whatever name TLS was for: that's why namespaces don't share one, and on `home` each app signs people in itself. A team adds a `ListenerSet`, a route and a
`Certificate` in its namespace. A namespace may use names ending in `.<namespace>.apps.<name>.k8s.<region>.sys`, its team's,
`.<team>.int`, and the short names NetBox gives its team (`<name>.go`), which the layer passes on (`names.tf`):
`components/admission` holds listeners and routes to that, and a `CertificateRequestPolicy` for each team holds certificates
to it. external-dns writes the first kind, from routes' hostnames alone, and is the only writer of addresses in that zone. A
team's name is two CNAMEs the team writes: the name to the app's, and its `_acme-challenge` to the app's `_acme-challenge`,
so the cluster never holds a team's key. An app's network policy admits the Gateway as `fromEntities: [ingress]`.

**The bootstrap is defined by rule, so a rebuild works at full capability.** It carries exactly
what Flux can't order with `dependsOn`:

- what Flux needs to run: the CNI, a CCM and the private CA's roots it trusts a cell by, routes back to its
  pods (Cilium's BGP config);
- CRDs a bootstrap-installed controller only looks for at start (Gateway API's, for Cilium);
- CRDs a bootstrap chart's *values* render objects of (Prometheus Operator's, the day one turns
  on a `ServiceMonitor`);
- secrets needed before External Secrets exists - then only its own token.

Each is applied from the file Flux reconciles, and Flux adopts it. **The fleet catalog names
them**: a component with a `bootstrap` kind (`operator`, `chart` by `order`, or `manifests`) is
installed by the bootstrap if the cluster takes it, with the CRDs of any `cilium.io` kind its
manifests hold, at Cilium's tag. The Job's ConfigMap is capped at 1 MiB, so a CRD bundle nothing
else upgrades is Talos's, a `KubeExternalManifestConfig` (Gateway API's, like Talos CCM); a
controller's own CRDs it upgrades itself stay the Job's, or `upgrade-k8s` would roll them back.
A new component that fits a rule joins the bootstrap in the same change.

**Nothing in a cluster reads NetBox.** Tofu writes what Flux needs into the `flux-runtime-info`
ConfigMap, and Flux substitutes it, strictly. The provider can't read an ASN's cluster, so the
ASN is in the data file, and must agree with NetBox's or the router drops every route.

**Flux runs a fleet, in rings.** `kubernetes/components/<name>/` is cluster-neutral: bare
manifests, a HelmRelease's values inline, no `kustomization.yaml`. What's true of a component
everywhere - its `dependsOn`, its part in the bootstrap - is in `components/fleet/catalog.yaml`.
A cluster's directory is its FluxInstance and its component list (`cluster.yaml`), joined by the
fleet ResourceSet into a Kustomization each. CI pushes `kubernetes/` as a signed OCI artifact,
`ghcr.io/iandrewt/homelab-fleet`: every main commit as `<next patch>-rc.<run>`, a `fleet/v*` tag as a
release. **A cluster syncs only its ring from Git**, `kubernetes/fleet/<name>/`: an
OCIRepository by semver range (`>=0.0.0-0` canary, `>=0.0.0` stable), verified against the
workflow's keyless signature. Promoting is tagging a release canary has run. **The bootstrap
installs exactly what the ring runs**: `homelab fleet files` resolves the ring to its artifact
and reads files at its commit with `git show`, never the working tree. It runs once: a later
release is Flux's to roll out, and changes nothing in tofu but `flux-runtime-info`. A new module
version or `revision` runs it again, on what the ring holds by then. Its Job is Helm itself, which owns what it applies as
`helm`, and a field with two owners outlives its removal from a chart. So a bootstrapped chart's release has drift detection
on, and helm-controller, with `--override-manager=helm`, takes over what Helm owned. **A lab for one starts with plain Helm**,
or it never sees this.

**What must ring goes straight to Grafana Cloud** ([docs/alerts.md](../../docs/alerts.md)): `alloy-metrics`, in Observability's
`telemetry`, sends only what `tofu/observability/grafana`'s alerts ask about, so they ring with everything of ours down. An
alert's team is its namespace's. What a collector reads of the API and the nodes is `components/telemetry-access`'s, since a
team's namespace can't grant it, and never a Secret.

**Renovate proposes every version under `kubernetes/`**, weekly (`renovate.yml`, `.github/renovate.json`): charts, Flux and
Postgres' image, but never Postgres' next major version. An image a release's values name in place of its chart's is
proposed too, so take it out once the chart has caught up.

**Machine secrets and configs are never in state or on Proxmox storage.** The secrets are
generated ephemerally, written once to 1Password (`_wo`) and read back ephemerally; a node boots
the metal Secure Boot ISO into maintenance mode, with no cidata, and gets its config over the
Talos API once the guest agent answers.

**Proxmox CCM is the only cloud-node**: it writes a node's provider ID (`proxmox://<cell>/<vmid>`,
write-once) and topology - the well-known `region` is the cell, `zone` the node, where a local
volume attaches. **Both CCMs run on the host network before there is a CNI**, through KubePrism.
The Proxmox API admits what NetBox tags `proxmox-api`: the node network, and CSI controllers'
pool. A cluster asks for its Proxmox integrations in its data file (`proxmox_integrations`), and
`admin/access` makes their tokens. **The host network is only for what must run before a CNI**;
a pod needing the Proxmox API gets a pod pool of its own, on a NetBox prefix the firewall
admits. Proxmox picks VMIDs and MACs; a node is reached at the EUI-64 of the MAC in its VM's
config. IPv6 comes first wherever Kubernetes orders families.

**A cluster's volumes are disks on its Proxmox cells**, made and attached by `proxmox-csi`. Each split storage the cell's file
gives the cluster (`kubernetes`) is a dataset of its own with a quota, since the driver's token can delete anything on a
storage it may use. `mirrored`, the default, keeps a volume until it's deleted by hand; `fast` is one disk, for what can be made
again. A volume belongs to VM `9000 + number`, which is never made, so rebuilding a node leaves it; `talos-vm` ignores its
disks for the same reason, so `disk_gb` sizes only a new node. No volume is in a VM's backup. The node snapshots `mirrored`'s
hourly, which undoes a bad change to a volume but goes with it when it's deleted: a database backs itself up.

**A database is a `Postgres`** ([docs/databases.md](../../docs/databases.md)), a kind of ours in `components/postgres/kind.yaml`, which
kro turns into a CloudNativePG `Cluster`, its `ObjectStore`, its nightly backup and the policy its instances reach each other by. A
team decides its version, size and backups, and can't make a `Cluster` itself. The image is a digest in `images.yaml`, so an
update there reaches every database, a replica first. Two instances on one Proxmox host is no second copy.

**kro holds only what each kind's own `ClusterRole` gives it**, by the label `rbac.kro.run/aggregate-to-controller`, and what its chart does:
every ConfigMap and CRD, no Secret, no pod. It checks each expression's
type, so both sides of a `?:` match, or are `dyn()`; `omit()` leaves a field out. After a change to a kind's schema its objects
say they aren't ready for a minute, and what they made is left alone, as it is if the kind itself is deleted.

**Backups are a service Platform runs.** A namespace's `backups` in the cluster's file says where its databases may back up to, and
`namespaces/backups.yaml` makes what that needs, holding the place itself in a ConfigMap in `kro`, out of the team's reach. A NAS gives the namespace
a bucket, whose key `platform/storage` writes to `/<cluster>/backups/<namespace>/<nas>`, and that namespace's `backups-reader` alone reads.
`aws` gives it a role instead, taken by its `postgres` service account, which every database runs as. Nobody else may read
those, a plan's role included, and what a database deletes is kept another 30 days. **Each database archives under a name of its own
for good**, its `status.server`: one made over another's backups starts, says it's healthy, and archives nothing.

**The label `cnpg.io/cluster` is CloudNativePG's alone to give**, which admission holds, since the network lets what has it reach
the API server and the backups, and the database's `Service` sends it connections.

**Pods are addressed like EKS prefix delegation**: Cilium's multi-pool IPAM hands nodes `/28`s
and `/80`s from shared pools as their pods need them, and BGP advertises the chunks. A pool is a
NetBox sub-pool of the cluster's block (`pods-default`, `pods-storage`), or a block of its own
(`pods-internet`), never wider than a `/64`; a pod joins one by `ipam.cilium.io/ip-pool`. **A
cluster has the pools NetBox gives it**: the layer passes them as JSON in runtime info, and the
`pools` component makes each pool and its advertisement. A Service joins an LB pool by its
`homelab.io/exposure` label, or gets no address. A new purpose is a NetBox role and a row in the
layer's `pools`, with its chunk size. The default pool is a plain manifest in `cilium-bgp`, for
the bootstrap. A pool's mask size is fixed once created, and at most 16 bits longer than the
pool. Nothing uses a node's `podCIDRs`.

**The API endpoint is anycast**: an `anycast` address per family in `kubernetes-api`, on every
control plane's `lo`, originated by Talos's `fabric` instance, so it routes before Cilium. Never
an L2 VIP: a `/128` on the link outranks the node's own address in source selection.

**Cilium's host firewall is the nodes' firewall** (`CiliumClusterwideNetworkPolicy`); Talos's
stays at accept, since on netfilter's input hook it drops what Cilium's proxy hands to Envoy. A
node is open from boot until Flux applies the policies.
