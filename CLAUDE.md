# homelab

Infrastructure-as-code for one home network (site `alfheim`, with `vanaheim` as a branch):
OpenTofu builds the Proxmox cells, Kubernetes clusters and guests, Ansible configures the hosts,
and **NetBox** is the source of truth for every address either of them uses. Breaking changes
are fine; migration shims are not.

## NetBox

**NetBox is the only place an address is decided, and everything reads it directly.** Its
*schema* - the Roles, tags, custom fields and policies every consumer reads it by - is the
repo's, in `netbox/schema.yaml`, which `homelab netbox apply` enforces; its *data* never is.
`docs/netbox.md` says what the data must hold.

| Layer | Reads it through |
|---|---|
| OpenTofu | the `netbox` provider, via `tofu/modules/netbox-site` |
| Ansible | `netbox.netbox.nb_inventory` for a team's hosts, `vars_plugins/netbox.py` for site facts |
| the UniFi gateways | `homelab unifi`, for their firewall, through Site Manager; `unifi/generated/<router>-frr.conf`, pasted in by hand, for BGP |

- Only `admin/cluster` (VNets, subnets, firewall sources) and a team's workloads (a cluster's
  networks, pools and API address; the DNS fleet's VMs) need NetBox. `root`, `access` and
  `images` take the API endpoint from the cluster file, and plan with NetBox down.
- There is no inventory file: `nb_inventory` builds it from device roles, platforms and sites.
- CI can't reach NetBox, so it checks none of this; run `homelab generate --check` against a
  reachable instance.
- **Look objects up by natural key, never by ID**: the instance moves (laptop, hosted,
  restored). `netbox.py` fetches each collection in bulk and joins on prefixes, vids, slugs and
  names. A device's name is unique only within its site, and a nested host carries no site, so
  an address joins its host by ID within one fetch, never across them.
- **A site is its slug** everywhere in the repo; its NetBox name is where it is, never committed.
- Each consumer is a NetBox user of its own (`schema.yaml`'s `users`, applied with `--identity`
  and an admin's token), with a read-only token in an API Credential: `NetBox API Token -
  Homelab` (the CLI; `NETBOX_ITEM_REF` overrides it), and `- Ansible` and `- Tofu` in each
  of `Platform`, `Network` and `Security`. The token is `credential` and the URL `hostname`, since
  OpenTofu's ephemeral item reads no custom fields. `nb_inventory` alone can't read the URL there, so each tree's
  `inventory/netbox.yml` states it.
- Site facts reach Ansible as `netbox_site` (plus `netbox_sites`, `netbox_zones`): the model's
  own dicts, from one `model.load()` per run. So Ansible runs under `uv run`.

Each fact lives on the object NetBox or a plugin already has for it. A custom field exists only
where NetBox has nothing, and points at a built-in object rather than a choice:

| Fact | Where |
|---|---|
| a segment (a tier crossed with a kind) | Prefix, role `<tier>-<kind>s`: `site-services`, `home-instances`, `global-services`... |
| a purpose's pool | Prefix, role `<purpose>`, inside a segment |
| a speaker group | ASN, assigned to the site, role `dns-fleet` or `kubernetes-cluster`; custom field `cluster` if it's a cluster's |
| what a speaker group may originate | Prefix, custom field `origin` → its ASN (a dynamic pool); IP, custom field `origins` (an assigned address, always a `/32` or `/128`) |
| who changes a record, and whose capacity it is | NetBox's Owner (a team) and Tenant (the team it's carved out for) |
| a cloud region | Site Group (`au1`), holding the site its AZs are at; a site in none is a branch. Regions stay geographic |
| an AZ | Location, `<region>-az<n>` (`au1-az1`), numbered within its region: the DC's space inside the room it's in, holding its racks; a house's rooms stay at the top of its site |
| a cluster | Virtualization Cluster: a Proxmox cell scoped to its AZ, named as gear (`alf-pve-01`); a Kubernetes cluster scoped to its region, `<region>-k8s-<purpose>` (`au1-k8s-shared`), its DNS path reversed (`shared.k8s.au1.sys`), custom field `number` its Cilium cluster ID, unique within a mesh. Its node or corosync network is the VLAN whose `cluster` names it |
| a CPU family | the host's CPU module; a VM inherits its host's, under `cpu=host` |
| a host's GPU | its module, profile `GPU`, in a PCIe bay: a node keeps its maker's drivers off, for passthrough, and gives it its largest BAR at boot (`gpu-rebar`) |
| the site's router | ASN, role `router`, assigned to the site; the Device, role `Router Firewall` |
| the VIDs a site may have | its VLAN group's `vid_ranges`: below 100 anywhere, 200-399 and the lab's trunks at a hub |
| a VLAN's gateway | the IP on the router's interface inside the VLAN's prefix; none on a VLAN-only network |
| how the router peers | the BGP plugin: a peer group per listen range, holding its timers and export policy (`NOTHING`); a session per speaker group allowed on a range - the router's device and address there, the group's ASN, the range as remote prefix, the group's prefix limit |
| what a guest's NIC joins | VLAN, custom field `vnet` - its SDN VNet in the zone the site's slug names |
| whether its guests can reach each other | VLAN, tag `isolate-ports` |
| what a source is | its zone: a VLAN's Role, or custom field `zone` (→ a Role) on a routed prefix or a block holding one zone's networks |
| who may reach a destination | its audience: custom fields `audience` (→ zone Roles, and `internet`), `audience_tags`, `audience_sites`, on a prefix - the default for what's on it - or on a Service where a port needs another. `netbox-site`'s `audiences` and `model.sources` expand it alike |
| a Service's ports | a Service Template |
| an address many hosts serve | an FHRP group, protocol `other`: the anycast addresses on it, the interfaces serving them (`anycast0`) its members, its Services on it. The recursor, and each cluster's API |
| a source narrower than a zone | a trust tag (`connector`, `breakglass`, `proxmox-api`, `nas-api`, `bmc-control`, `storage-client`, `acme-ca`) on a sub-pool, a VLAN, or a device or VM (covering its primary addresses): a rule names the tag, never an address |
| a BMC | its device's `oob_ip`, named `idrac-<service tag>` |
| a host's SSH host key | Device or VM, custom field `ssh_host_key`: made on the host, recorded by `homelab pin ssh` once checked. Ansible connects by its primary address's name and takes no other key; with DNS down or the first resolver unbuilt, `--limit <host> -e ansible_host=<address>`, held to the same key |
| what a host admits | its Services, which `host_firewall` makes its nftables from; nothing else comes in |
| a resolver | Device or VM, role `dns-resolver`, holding its authoritative address per family, named `<host>.titmuss.zone` as its NS records name it; a VM's size, cluster, host and VLAN are what `network/dns` builds |
| a CA | VM, role `certificate-authority`, tenant Security, its size, cluster, host and VLAN what `security/pki` builds |
| a tunnel connector | VM, role `tunnel-connector`, tenant Network, on a VLAN tagged `connector`: a site's Cloudflare tunnel, dialled from inside. Whoever comes through it arrives from its address, so it's a host of its own, never a resolver |
| the recursor | FHRP group `recursor`, the global `dns-recursor` pool's address, `dns.titmuss.zone`, originated by every fleet |
| which view names an address | the view holding the longest prefix with any: `_default_` the home blocks, `public` the nameservers' and the recursor's pools, so their glue follows NetBox. netbox_dns writes a PTR only in its forward record's view, so those PTRs are stated |
| what DHCP hands out | the DHCP plugin: a server per site router, a subnet per IPv4 network with its pool, lease time and options. No reservations: a rule names a host by its EUI-64 |
| the zones' one primary | that Device or VM, tag `dns-primary` |
| zones and records | `netbox_dns`, which writes A/AAAA/PTR from each IP's `dns_name` |
| a device's name | a pet from a theme (RFC 1178: mimir, yggdrasil); gear `<site code>-<role>-<nn>` (`alf-gw-01`), the code in the Site's `facility`; the plant as TIA-606 labels it - a panel by its letter (`alf-pp-a`), a jack by the panel port it lands on (`alf-A23`), power by its circuit (`alf-N3-01`) |
| a name | by what answers for it: what the cloud runs at a site `<host>.<site>.infra.titmuss.zone`; an address that exists for a service `<resource>.<service>.<region>.sys.titmuss.zone`, a CNAME where it's a machine's interface; the home's devices `<device>.<site>.home`; a team's `<team>.int`, by its own key; a client `clients.<site>.home`, never trusted and never a target |
| a service's short name, and whose it is | `<name>.go`: a CNAME in `go` to the same name in the team's zone (`grafana.go` → `grafana.<team>.int`), and another for its `_acme-challenge`. Network grants it once; the team's own records say where it leads. Which other teams may reach it over WARP: the record's custom field `audience_teams` (→ Tenants) |
| a zone whose owner writes its records | `netbox_dns` zone, tag `rfc2136`, its tenant the owning team: octoDNS leaves it alone |
| whether a zone is signed | `netbox_dns` DNSSEC policy on the zone |

A **purpose is a prefix Role**: adding one is a Role and a prefix, and no list in the code
changes. Descriptions are short noun phrases that stand alone, empty where the name says it.

## Ownership

Each file is a contract for one thing, and nothing reaches across:

| Source | Owns |
|---|---|
| NetBox | addresses, prefixes, VLANs, and what each machine is |
| `tofu/identity/tenancy/teams/<team>.yaml` | which teams exist: each one's Entra group, 1Password vault, state role, the roles of its own account access manager hands it, and the address it answers on (Security's is every account's SECURITY contact). Never who is in them - that's Entra's |
| `tofu/platform/aws/accounts/<account>.yaml` | which member accounts exist: each one's name, OU and owning team. Its slug is its alias, its root email's tag and every layer's key for it |
| Entra (`tofu/identity/entra/*`) | people and their groups; an app per platform instance, vended from its data file |
| `tofu/platform/proxmox/clusters/<name>.yaml` | a Proxmox cell: nodes, storage, MAC prefix, the API endpoint, what it grants each tenant |
| `tofu/platform/proxmox/images/<site>.yaml` | the site's pinned image library, on storage every cell there mounts |
| `tofu/platform/kubernetes/clusters/<name>.yaml` | a Kubernetes cluster: versions, node classes, VMs, the cells it may use, the integrations it asks them for |
| `tofu/platform/storage/nas/<name>.yaml` | what Platform keeps on a NAS: the S3 bucket and key of each namespace whose databases back up there |
| `kubernetes/fleet/<name>/` | the ring a cluster runs, and nothing else Flux reads from Git |
| `kubernetes/teams/<team>/<namespace>/` | what a team runs in its namespace, which Flux deploys with that namespace's rights alone |
| `tofu/observability/grafana` | the Grafana Cloud stack: every alert, and which team each rings. Who is in a team there is set by hand |
| `tofu/<team>/<kind>/` | a team's workloads, a layer per kind with a workspace per instance |

The API `endpoint` is in the cluster file, not NetBox: it's a name, which a re-IP doesn't change.
Search domains, like resolvers, are UniFi's, per network (option 119).

## Addressing

**Nothing is derived.** NetBox states each prefix and address, and `model.py` joins rather than
computes; what a prefix must satisfy is NetBox's own containment. The design is in
`internal/design/address-plan.md`, locations and names in `internal/design/location-plan.md`.

- A **class** (land, cloud, lab) is a container prefix; a purpose is a **role** on a prefix. A
  prefix carries a VLAN or a role, rarely both.
- An address belongs to a site when it falls **inside one of that site's prefixes**; a VLAN's
  gateway is the router's address inside its prefix, never the first one in it.
- A site's VLANs are the **active ones in the VLAN group named by its slug**. `model.py` and
  `netbox-site` both join that way, and have to agree.
- **Zones are NetBox's**, and so are their records. A site's forward zone is
  `<slug>.infra.titmuss.zone`. Only the `_default_` view is internal; a zone of the same name in
  another view is somebody else's copy.
- **octoDNS writes the records** (`homelab dns`) from the internal view to the one primary,
  deletes included, through an SSH tunnel to its API, which is on loopback, held to the host key NetBox
  pins; every other server replicates, by transfers and notifications signed with a key they all hold,
  never trusted by address. Ansible only creates zones, with NetBox's SOA
  (octoDNS would use PowerDNS's default), so a new zone needs the resolvers play before its first
  sync. A zone tagged `rfc2136` is its owner's - a cluster's `apps.<name>.k8s.<region>.sys`, a
  team's `<team>.int`, a site's `clients.<site>.home`, a NAS's `_acme-challenge` - and `homelab dns`
  lists every other zone by name, so octoDNS never sees it. It's written with a key of its own, named
  after it, which `network/update-keys` makes in its owner's vault and the resolvers play installs on the
  primary; no update policy script, since PowerDNS drops its own checks for one. A zone holding another's delegation publishes its DS, read
  from the primary. The `public` view goes to Cloudflare (`titmuss.house`, `titmuss.zone`) and
  Route53 (`titmuss.au`), where the ownership processor leaves the platforms' names alone.
- **A zone is signed while its DNSSEC policy is active.** PowerDNS honours only the policy's key
  templates, with NSEC; leave NSEC3, CDS/CDNSKEY and every timing unset. Keys are made once and
  rolled by hand; `homelab dns keys backup` copies them to `Break-glass`, and a rebuilt primary
  imports them (`homelab dns keys restore`), so every DS holds. Every resolver trusts the DS the control node reads from the primary each run,
  and gives an unsigned internal zone a negative anchor. For a client validating itself, `infra`,
  `sys`, `home`, `int` and `go` are secure delegations from Cloudflare's `titmuss.zone` to
  `hugin.titmuss.zone` and `ratatoskr.titmuss.zone`, and each delegates its children the same
  way, so a new site, region or team never touches Cloudflare.
- **The default is DHCP**: DHCPv4 and SLAAC, resolvers and search list from the lease, so an
  install seed is the same for every host; a mutable Proxmox guest's resolvers are its seed's, its
  node's, the recursor, until IMDS, and ymir's the lease's. **A network's resolvers are its DHCP's**:
  the resolvers' VLAN, `DNS`, hands out its gateway, since nothing a resolver needs to build itself
  may come from the VIP it will serve, so no host pins any.
- **A leased address is status `dhcp`**, recorded once leased, never decided ahead; `active` is
  what a host configures itself, `reserved` held and unused. The only static addresses are
  Proxmox nodes', a NAS's management (its UI binds only to those, and otherwise to every network it's on), gateways and
  routed service addresses; on a VLAN-only network each interface's is its EUI-64.

## BGP

Routed blocks carry no L2 and are originated by BGP, laid out **tier → kind → speaker group →
purpose**. A **speaker group** shares an ASN: a DNS fleet, a Kubernetes cluster, the router.
**Only platforms speak BGP**: a tenant's routed address is a platform's load balancer.

- The router **accepts a block** (`permit <block> le 32`) and **listens on a range** (`bgp listen
  range`): the `DNS` VLAN, and one summary of every cluster's node network. A new speaker or cluster
  needs only a session for its ASN.
- **Acceptance is bound to the route, not the peer**: a peer group per listen range, `remote-as
  external`. A group whose `tcp_md5` is set has a password per site (`BGP Password - <site>
  <group>`, in Network), which every speaker on its ranges must sign with: a Raspberry Pi's
  kernel can't, so `DNS` has none. A route is accepted only from a group with a session on that range, inside
  something it originates, *and* with it first in its AS path (`^<asn>_`) - so a node claiming
  the DNS fleet's ASN still can't originate the recursor, and a route Talos carries on from
  Cilium still names the cluster first. All generated from NetBox. No communities.
- **ASNs are 32-bit, `42CSSGGNNN`**: class, site, group, instance, from a NetBox ASN range per
  class. The router is group 00; Kubernetes' internal instances are the cluster's +1 (Talos's
  workload VRF) and +2 (Cilium).
- **An FRR speaker's one IPv4 session carries both families**, since FRR sets an IPv6 route's
  next hop to the interface's global address. Talos's GoBGP can't (its IPv6 next hop over IPv4
  is IPv4-mapped, which the UDM won't install), so a listen range has an IPv6 twin carrying IPv6
  only, Talos peers with both gateways, and a mapped next hop is denied. `extended-nexthop` waits
  on the UDM's 4.19 kernel. **Policy is required at both ends**: each direction that should carry
  nothing says `route-map NOTHING`. GTSM is off: Talos can't set a TTL of 255.
- **A speaker replies from its routed addresses through the router**: a source rule sends them
  to a table holding only the default via the VLAN's gateways (`frr_bgp_reply_table`), or a
  same-VLAN client's answer goes on-link and the router's firewall drops half the flow. A control
  plane has the same rule for the API's address, whose clients are the cluster's workers. The router
  holds such a reply to its zone rules even within a VLAN, so each needs a policy that allows its return:
  `homelab unifi apply <site> clusters` writes the API's.
- A speaker's **service address** is from its own block, on `lo`; an anycast address is what
  clients are configured with. The resolvers' anycast address is on `anycast0`, held down
  (`activation-mode: manual`) and raised by `anycast-check` only while what it fronts runs
  (`frr_bgp_anycast_needs`) and answers (`frr_bgp_anycast_check`: an internal name, and a public
  one validated while a root server answers), unless drained (`/var/lib/anycast/drain`); it never
  starts what it needs. An internal name that doesn't validate is logged, never withdrawn: every
  server shares the fault. `import-check` advertises it only while the link is up.
- **Between sites is Site Magic, UniFi's OSPF**, IPv4 alone. UniFi refuses our `router ospf`,
  so a hub's *Redistribute to SD-WAN* (`redistribute bgp`, E1) offers every BGP route, and **a
  tier is reach by firewall**: spokes learn a hub's site segments, and its zone policies drop
  them. A spoke's gateway can speak BGP too (the Express 7 does). Another site's IPv6 is
  reached over the internet, so each site rejects the others' GUAs below an Allow for their
  `internet` audience, and Happy Eyeballs takes IPv4; DNS is never rewritten for it.

## Cloudflare Zero Trust

People reach what's private through WARP, over a tunnel per site that `network/connectors`' VMs dial out.
`network/cloudflare` makes the tunnels and everything that decides who gets through them, from NetBox: **what's granted
is a name**, an Access application for each with the ports of its Services whose audience, their own or their prefix's,
names the `connector` tag. One whose audience has `people`, at every site, is for anyone who signs in, since a person
away is at no site; any other is for the team that's its address's tenant, else Platform. A short name in `go` is one too,
on 443, for the team it leads to and the others its record names (`audience_teams`), since NetBox holds no Service for an
app on a Gateway. Each team has one reusable policy, and `people` another.
Everything else private is blocked.

- **A zone decides the path.** `infra`, `sys` and `go`, what runs the place, go through Cloudflare from home too;
  `titmuss.house` and a site's `home` go direct at home; `titmuss.au` is public, never behind its proxy, a tunnel or Access.
- **How long a sign-in lasts is the organisation's WARP session**, a week, set by hand: an application's own length does nothing
  once it takes WARP's sign-in. A Gateway policy holds the ports of teams' applications to 8 hours, so one people have on
  such a port is held to it too.
- **Cloudflare answers for a name it routes with an address of its own**, having asked the recursor through cloudflared,
  and so can match it on any port. A route is a suffix, and says which tunnel, never who: one each for `infra` and `sys`,
  one for each granted name outside them. Gateway allows what no policy matches, so no route is made before the policies.
  A route moved to another tunnel may not take until its name has gone unused for some minutes: leave what answered at the
  old one in place until traffic is seen at the new.
- **It matches the name that was asked for**, so an application lists its machine's aliases too, from `netbox_dns`, which
  only the `restful` provider reads. An alias of an alias is as deep as it looks.
- **A device knows it's home by the beacon**: a self-signed certificate dnsdist serves on the recursor's 443, which only
  our networks reach, pinned by its fingerprint. The certificate and its key are one PEM, `Managed Network Certificate -
  home`. The `Home` profile sends what people reach directly to the recursor (`titmuss.house`, `home`, and each name
  granted to anyone who signs in); WARP must never route the recursor's address, since it keeps the beacon's out.
- **Away, only what's ours goes through WARP, unless its user is in `Cloudflare Travel`**, whose devices send everything but
  the network they're on. Cloudflare learns of a change in the group at the next sign-in. `titmuss.au` is no exception: it's
  public, so Gateway lets through every prefix whose audience has `internet`.
- The `away` profile falls back to no resolver of ours, or Cloudflare would never see the name. It answers with an
  address of its own under the zone's signature, so a client validating DNSSEC leaves that to Cloudflare on WARP's
  interface alone: `resolvectl dnssec CloudflareWARP no`, from a unit bound to it, since WARP makes it anew each time.
- **A cluster's apps come in by a tunnel of its own**, `kubernetes/teams/network/connectors`: two copies of `cloudflared`, in front of
  the Gateways of namespaces whose apps people reach over WARP. What repairs a cluster, its APIs among it, stays the VMs'.
  A short name's other names, which Cloudflare matches too, are wherever DNS says it leads.
- A site has a tunnel once it has a file in `network/connectors/sites/`; one without is reached through another's,
  over the SD-WAN, by IPv4 alone.
- `homelab unifi apply <site> connector` lets the connectors through the firewall, network by network: exact names and
  ports are Cloudflare's.
- **The VMs are looked after through themselves**, so one at a time: their play leaves the one it restarts and comes back
  through the other, and a plan that would replace both takes a `-target`, then the play, before the next.
- The organisation, its sign-in through Entra and the dashboard's SSO, which rests on it, are still set by hand.

## Kubernetes

`.claude/rules/kubernetes.md` holds the clusters' design, loaded with their files. **Nothing in a
cluster reads NetBox**, and **machine secrets and configs are never in state or on Proxmox storage.**

## Host networking

Every host is **netplan → systemd-networkd, with systemd-resolved**, and every interface it has
is in netplan, but for ymir's default, networkd's own in `/usr` (`89-ethernet.network`): on first
boot netplan's generator runs before sysusers makes the group networkd reads its output as. Roles write netplan and assume networkd; an OS's quirks belong to its bootstrap
or its own role.
Proxmox is the exception: ifupdown2, which `proxmox_node` writes from the node's NetBox
interfaces, with a static `resolv.conf`.

**A host admits what its NetBox Services do**, through nftables (`homelab.linux.host_firewall`,
from Network's tree, one host at a time, rolled back to the last ruleset unless Ansible can still
connect); UniFi can't see traffic within a VLAN. A Proxmox node's firewall is tofu's.

**The baseline is `homelab.linux` and a collection per OS** (`ansible/collections/`), which
`baseline.yml` applies by each host's distribution, failing a host whose OS has none.
`homelab.linux` is what any systemd Linux shares (`sshd`, `host`, `host_firewall`, `cloud_init`,
`guest_agent`), loading what differs from `vars/<os_family>.yml` or `tasks/<os_family>.yml`, and
its `tests/linux.yml` proves it on each family it claims. Debian's own is `homelab.debian`'s
`hardening` and `network`. Every role takes plain variables, so tenants can use them too; the
trees map NetBox onto them in their own vars. `hardening` sets CIS's settings as facts where the
inventory sets none, since DEBIAN13-CIS's defaults outrank any other role's; a host overrides
one with its own `deb13cis_*`. A host built from one of `images/` is grouped by its bake and its
image too, the bake from its facts and the image from `IMAGE_ID` in
`/usr/lib/homelab/image-release`: `images.yml` is what every image shares, `bake_<distribution>_<major>_<architecture>` an architecture's, and `image_<image>` the
image's own. **A ymir host's baseline is its image**: grouped `family_ymir` by `HOMELAB_FAMILY`, it
takes no hardening, sshd or image role, since a file a host writes in `/etc` stops following the
image; only `host` (its accounts, and sysupdate's reboot window as its upgrade timer) and
`extensions` (the components its group_vars name, enabled, installed and merged). A role that installs
does so only while `<role>_install`, which `family_ymir.yml` turns off: what it runs is an extension's,
so it writes the whole of its `/etc`, since an extension carries none of its packages'. The resolvers'
roles write PowerDNS's configuration themselves, no galaxy role between. `ansible/tests/`'s
`resolver-{primary,secondary}.yml` and `step-ca.yml` prove such roles on a booted ymir (`homelab image
extension test --playbook`), each run twice, the second changing nothing; `images-test.yml` runs them where a
change touches what they read, and builds no image for a change only they and the extensions read.

**`step_ca` is a CA whose keys its TPM holds**, run twice around a ceremony: the first run makes each of
`step_ca_keys` and its request, which `ansible/security` brings back to `pki/`, and the next, given what the roots
signed there, serves with `step_ca_key`. A key is `<purpose>-<region>-<nn>`, and `pki/`, the VM's `/etc/step-ca` and
the published certificate all name it so; the next key takes the next number, and none is deleted but by hand. **Whatever trusts it takes every root in `pki/`**: `homelab.linux.host` puts them in a mutable host's store
(`host_trusted_roots`) and takes out any that's gone; a ymir host's are its image's, which every build lays out from `pki/`. `pki_publish` serves the roots' certificates and CRLs over plain HTTP beside it, at `pki.titmuss.zone`. step-ca permits a name either its root
or its intermediate does, so the certificate template refuses what the intermediate doesn't.

`.claude/rules/images.md` holds how images and their extensions are built, released and
updated, loaded with their files.

**On a Proxmox node, Ansible owns the host OS and tofu owns Proxmox's resources**: SDN, the
firewall, storage definitions, access and guests are tofu's; the node's interfaces, resolvers,
apt and ZFS are Ansible's, since Proxmox's API makes no dataset. Ansible never reads a cluster
file: who a storage is split between is stated on both sides (its `tenants` and `kubernetes` in the cluster
file, a dataset with a quota each in `proxmox_node_datasets`), and a missing one leaves the storage
inactive. A node's certificate is ordered by `admin/root`, from the cell's `acme_directory`, and renewed by the node.
The SDN zone is the nodes' tagged bridge in NetBox, its name and MTU the same on every
node or the cluster layer fails. SDN owns `<bridge>.<vid>` for every VNet, so a node joins a
VNet with an address on the VNet's bridge, and a host-only VLAN with a subinterface.

**An MTU is the interface's own**, as large as it can run, on its NetBox interface: the switches
carry 9216 on every VLAN (UniFi's jumbo frames are all or nothing), so nothing is stated per
VLAN, and a guest's NIC takes its VNet bridge's (`mtu = 1`). Between hosts on one VLAN at
different sizes, TCP's MSS settles it; across the router, PMTUD, so ICMP errors pass as related.

## cloud-init seeds

**A VM's seed is Proxmox's own**, written from its config (`linux-vm`'s `initialization`): its name,
its keys, `ip=dhcp` and `ip6=auto`. Nothing uploads a snippet, so no tenant writes anything a node
reads. Its resolvers are its node's, the recursor's, and the node's `resolv.conf` has no search list
to leak. Tenants have no user-data until
IMDS replaces the drive.

What we write ourselves, a Pi's or an installer's:

| Document | Holds |
|---|---|
| `meta-data` | identity: `instance-id`, `local-hostname`, `public-keys`, `region` |
| `vendor-data` | what is true of the *image* |
| `user-data` | only what is host-specific |
| `network-config` | DHCP and SLAAC, the same for every host |

- The hostname comes from `local-hostname` alone. Nothing sets a timezone: UTC, and a schedule
  meant in local time names its zone (`OnCalendar=*-*-* 03:00 Australia/Sydney`).
- **Always write `user-data`, empty if there's nothing to say**: NoCloud requires it, and
  without it skips the whole seed silently.
- `#cloud-config` must be the first line of a cloud-config we generate. user-data is copied
  through as bytes, since what reads it may not be cloud-init (Talos's machine config).
- **ymir has no cloud-init**: `seed-credentials` reads Proxmox's drive as `Cloudinit.pm` writes it,
  the user-data's `hostname` and `ssh_authorized_keys` into `/run/credstore` for
  `ImportCredential=` (`system.hostname`, `ssh.authorized_keys.debian`; any user but `debian` fails
  it). It ignores the network-config: networkd's own default takes the lease. Its label is `cidata`
  or `CIDATA`. **A Pi's identity is credentials on its ESP** (`/loader/credentials/`, the null key), which
  systemd-boot hands every stage: `system.machine_id`, since systemd takes a firmware UUID only in a VM
  and `/var` is bound to the ID; the hostname, and the key. It masks `seed-credentials`.
- A mutable image keeps its host keys (`ssh_deletekeys: false`): Proxmox's instance ID changes with a
  VM's keys or network, and NetBox pins the keys.

## Identity

`.claude/rules/identity.md` holds Entra, the AWS organisation, GitHub's settings and how CI plans
and applies, loaded with their files. **Nothing unattended applies Entra's states, the seed, the
tripwires, anything in Azure or `security/github`**: they're applied by hand.

## Layout

`tools/src/homelab/` is `netbox.py` (one bulk fetch, no IDs kept), `model.py` (only the joins
NetBox doesn't make - containment, a VLAN group's scope, a zone's view and policy - into plain
dicts Ansible reads as they are) and `render/` (pure functions from the model to file content:
`frr.py`, `seed.py`, and `ifupdown2.py`, which `proxmox_node` reaches through a filter plugin).

**Don't write a check that restates what's used.** Data that doesn't fit fails where it's used.
A check earns its place only where the failure would otherwise be silent, where the data is
consumed: `unzoned` in `homelab dns plan`, identity collisions in `admin/access`, a VNet joined
as a subinterface in the ifupdown2 renderer.

**State is laid out by the team that owns it**: a layer's key is its path under `tofu/`,
`<path>/terraform.tfstate` or `<path>/<workspace>/terraform.tfstate`, and the same path is its
KMS encryption context (`alias/tofu-state`). Both are in the Tofu State account, which only
bootstrap and an activated run administer, and the bucket keeps every version under Object Lock for 90 days.
A team's role, `tofu-state-<team>`, which only bootstrap changes, may touch only
`<team>/*`, and a layer reaches it as profile `homelab-state-<team>`, which `homelab aws profiles`
writes with every other role account access manager gives you (`aws sso login` first). Moving a layer: change its `key`
and `encryption_context` together, then `tofu init -migrate-state`.

## Commands

```
uv run homelab netbox plan        # what NetBox's schema lacks; `apply`, with the Schema token, adds it
uv run homelab generate           # rewrite derived files; --check reports drift
uv run homelab dns plan           # what octoDNS would change, and a checksum
uv run homelab dns apply <sum>    # apply that plan, only if it still matches
uv run homelab pin ssh <host>     # record a host's key once it's checked, with your own token
uv run homelab aws profiles       # a profile for every role account access manager gives you
uv run homelab activate <run>     # render an org-tier run's plans yourself, or check a release's tag, then activate it
uv run homelab unifi apply <site> <step>   # a step of the firewall, dry-run until --apply
uv run pytest
gh actions-lock                    # after changing a workflow's `uses:`; its extension is github/gh-actions-lock
(cd broker && go test ./...)       # the approvals broker, in Go
broker/build.sh v0.1.0 <dir>        # its release, the same zips anywhere: docs/approvals.md

uv run homelab bootstrap pi --device /dev/sdX --hostname ratatoskr --site alfheim \
  --ssh-key-ref op://...
uv run homelab bootstrap proxmox --host yggdrasil   # its answer inside its cell's newest ISO
uv run homelab image bake x86-64                       # what every image of the architecture lays over
uv run homelab image build debian-13-amd64-vm          # over its bake, baking it if it isn't current
uv run homelab image test debian-13-amd64-vm           # boots it twice, as new VMs, and checks its contract
uv run homelab image extension lock                    # each extension's lock, again where it moved; --check fails instead
uv run homelab image extension build pdns-recursor     # at its locked version, over each of its images' trees
uv run homelab image extension test ymir-amd64-vm      # the image's build, taking each built extension by sysupdate
uv run homelab image extension test ymir-amd64-vm --playbook ansible/tests/resolver-primary.yml   # and the roles over them
uv run homelab image derive <image> <base> <yours> --playbook <yml>   # docs/images.md

cd ansible/network && uv run ansible-playbook site.yml --limit <host>   # or ansible/platform, ansible/security
tofu -chdir=tofu/platform/proxmox/admin/cluster plan   # workspace alf-pve-01
tofu -chdir=tofu/platform/kubernetes plan             # workspace au1-k8s-shared
tofu -chdir=tofu/network/update-keys apply -replace='onepassword_item.key["<zone>"]'   # roll a zone's key, then the resolvers play
uv run homelab fleet resolve au1-k8s-shared           # the artifact its ring runs
```

## Secrets

1Password is read through its SDK, never by shelling out to `op`: OpenTofu through the
1Password provider, everything else through `homelab.secrets`. Locally that's the desktop app
(`OP_ACCOUNT`), one approval per process; `OP_SERVICE_ACCOUNT_TOKEN` is for CI. Ansible's
secrets are declared in each tree's `inventory/onepassword.yml` and resolved by
`vars_plugins/onepassword.py` in Ansible's own process, since a task's worker would ask again;
`lookup('secret', ...)` is for the inventory alone.

- **Vaults are access boundaries, by team**: `Platform`, `Network`, `Security`, and `Break-glass`, which only
  tools run by hand read. `admin/access` writes a tenant's Proxmox token to its team's vault,
  and the cell's own to the cluster file's `onepassword_vault`.
- **A tenant knows a cell only by what Platform vends to its vault**, never Platform's files:
  `Proxmox API Token - <cell> tenant-<team>`, read ephemerally; `Proxmox Grant - <cell>` (the
  endpoint, `insecure`, its disk and backup storages) from `admin/access`; and `Proxmox Image Library - <site>`
  (each image's volume ID, once downloaded) from `admin/images`. Neither holds a secret, so a layer
  reads them into state. Which cells it uses is its own file, since a provider's `for_each` is static.
- **An item is titled `<Subject> <Kind> - <variable>`** in Title Case, except what's lowercase
  itself: `Proxmox Root Login - yggdrasil`, `Proxmox API Token - alf-pve-01 cluster`, `NetBox
  API Token - Ansible`. No brackets or commas: an `op://` reference takes only letters, digits,
  `-`, `_`, `.` and spaces. The personal vault is `Personal` to the SDK, whatever the app says.
- Items tofu writes are tagged `homelab/managed-by-tofu`, Password items with a `token` section
  until the provider can write an API Credential.
- A team signs in to its hosts with `SSH Key - <team>`: Platform's for root on Proxmox nodes,
  Network's for its guests and ratatoskr, Security's for the CA; a team's Ansible tree offers ssh that key alone
  (`ssh_key`, with `IdentitiesOnly`). No key is ever in the repo, only its item's reference.

## Conventions

**Comments are exceptional.** Explain why, never what, and only when the code can't. If you're
writing a second line of comment, ask whether the code should be clearer instead.

```
Good:  # Reboot before resize: pending changes include the old disk size
Bad:   # Update the size in the update body to match the plan size when the disk is
       # growing. Without this, the UpdateVM API call creates a pending change with...
```

**Tests earn their place or go.** Worth writing: a rule not visible from one function, a contract between modules, a protocol another tool must accept.
Not: arithmetic you can read, or that something *doesn't* appear in output. Never read live
NetBox or a real cluster file from a test; `conftest.py` builds a synthetic snapshot.

**Commits** follow Conventional Commits, signed off (`-s`), with a `Co-Authored-By: Claude ...`
trailer and never a `Claude-Session` one. **A PR of our own lands by fast-forwarding `main`
locally** once CI passes, so its signed commits reach `main` unchanged (GitHub's rebase rewrites
them unsigned). A bot's lands the same way: Dependabot's and Renovate's commits are signed by
GitHub, and `pins.yml`'s are re-signed by you, keeping the bot as author.

**An image or extension is released by a signed tag**: `.claude/rules/images.md` says how.

**`internal/design/` can lag the code.** Verify against it before citing one.

## Gotchas

- ansible-core 2.19+ doesn't process backslash escapes in Jinja string literals: build strings
  without them (a `|` block for a trailing newline, `select`/`reject` for a backreference).
- The `root` layer authenticates as `root@pam` with `PROXMOX_VE_PASSWORD`: nothing less can
  create `tofu@pve`.
- A new cell's certificates are self-signed, so its cluster file says `insecure` until `admin/root` has ordered
  the CA's, as it would again if they expired with the CA down. Its endpoint is the cell's name, `<cell>.<site>.infra.titmuss.zone`, a record per
  node in NetBox (a CNAME while there's one), served by ratatoskr, so the DNS fleet's primary is built
  first. A down node fails a plan until its record goes.
- `ansible/roles/DEBIAN13-CIS` is a galaxy install, gitignored.
- A handler's name is global to its play, and DEBIAN13-CIS's sshd handlers listen on `Restart
  sshd`: a role of ours whose handler shares a name or topic with CIS's runs on CIS's notify,
  before its own vars are loaded.
