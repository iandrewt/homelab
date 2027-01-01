# A team's namespace

A team runs what it likes in a namespace of its own. Platform makes the namespace, and keeps what's inside to itself.
This is how to ask for one, what you get, and what you decide.

## Ask for it

It's a line in the cluster's file, such as
[`au1-k8s-shared.yaml`](../tofu/platform/kubernetes/clusters/au1-k8s-shared.yaml):

```yaml
namespaces:
  netbox: { team: network }
```

Or with more to say:

```yaml
namespaces:
  minecraft:
    team: household-it
    cpu: 4
    memory: 16Gi
    storage: 50Gi
    egress:
      sessionserver.mojang.com: [443]
    ingress:
      internet: [{ port: 25565 }]
```

| | | Unless you say |
| --- | --- | --- |
| `team` | whose it is, from [`teams/`](../tofu/identity/tenancy/teams) | |
| `cpu` | cores its pods may request, in all | 2 |
| `memory` | what its pods may use, in all | 8Gi |
| `storage` | what its volumes may hold, in all | 20Gi |
| `backups` | where its [databases](databases.md) may back up to: a NAS, or `aws` | nowhere |
| `gateway` | whether it has a Gateway of its own, for apps people reach over WARP | no |
| `egress` | names its labelled pods may reach outside the cluster, and the ports there | none |
| `ingress` | ports it takes from outside the cluster on an address of its own | none |

Platform then applies `platform/aws/kubernetes` and `platform/kubernetes`. A team with its first namespace needs its
`<Team> Kubernetes Operators` group first: `identity/entra/directory`, [its settings](entra.md#elevation), then
`identity/entra/apps`.

## Put something in it

**Flux deploys what's in `kubernetes/teams/<team>/<namespace>/`** in this repo, and takes out what you take out. It does so as
your namespace's own account, `flux`, which can change what an app is made of and nothing outside the namespace. Until there's
something there, the namespace's `Kustomization` says its path isn't found.

A `HelmRelease` works too, with `serviceAccountName: flux`, from an `OCIRepository` or `HelmRepository` beside it.

Each pod meets Kubernetes' [restricted](https://kubernetes.io/docs/concepts/security/pod-security-standards/#restricted)
standard. A container that doesn't say gets 10m of CPU, 64Mi of memory and a limit of 512Mi. None is given a token for the
Kubernetes API: one that needs it mounts it from a projected volume.

**Each container's root is read-only**: set `readOnlyRootFilesystem: true`, and mount an `emptyDir` where the program writes,
often `/tmp`. If it can't run that way, say why in the pod's `homelab.io/writable-root` annotation, and it may write.

Give each container probes, since nothing makes you:

- **Readiness** says it can take traffic. Without one, a rollout moves on to the next pod before the last has started.
- **Liveness** says it needs a restart. It should ask only about the program itself: one that asks the database too
  restarts every pod when the database is down.
- **Startup** holds the other two off, for a program that takes a while to start.

## Label it

Give every pod Kubernetes' own labels. Your policies choose pods by them, and logs and metrics will be sorted by them:

| `app.kubernetes.io/…` | | NetBox's queue |
| --- | --- | --- |
| `name` | the software | `valkey` |
| `instance` | this one of it, in a name that makes sense on its own | `netbox-queue` |
| `component` | its part in the application | `queue` |
| `part-of` | the application, on every pod of it | `netbox` |

A chart sets most of them. Leave out `version`, since the image says it and a label can be wrong, and the team, since that's on
your namespace.

## Let traffic through

Nothing gets in or out but DNS until something says so.

**Inside the cluster, you say**, in a `CiliumNetworkPolicy` or a `NetworkPolicy` of your own. To reach another
namespace, you allow it out and its team allows it in. This lets an app reach its database, and the Gateway reach the app:

```yaml
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: app
spec:
  endpointSelector:
    matchLabels: { app.kubernetes.io/name: app }
  ingress:
    - fromEntities: [ingress]
      toPorts:
        - ports: [{ port: "8080" }]
  egress:
    - toEndpoints:
        - matchLabels: { cnpg.io/cluster: main }
      toPorts:
        - ports: [{ port: "5432" }]
```

**What passes the cluster's edge is in the cluster's file**, for Platform to agree to. A policy of yours that names an
address, a DNS name or `world` is refused.

- **Out**: `egress`, by name, or a pattern such as `*.example.com`. Give a range only for a program that keeps the addresses it
  looked up, since a name's others are forgotten within a minute. Only your pods labelled `homelab.io/egress: "true"` may
  use it, so label those that need it: a database seldom does.
- **In, for HTTPS**: a Gateway, by who the app is for. Add a `ListenerSet`, a route and a `Certificate`.
  - **People, over WARP**: `gateway: true`, and your `ListenerSet`'s parent is the Gateway named after your namespace. Nothing
    outside the cluster reaches it but the cluster's connectors, and Cloudflare asks who someone is first.
  - **A household's devices too**: the parent is `home`, which needs nothing in the file and which every home's network reaches.
  Its names may end in `.<namespace>.apps.shared.k8s.au1.sys.titmuss.zone` or `.<team>.int.titmuss.zone`.
- **In, for anything else**, a game server for one: `ingress`, by who it's for (`site`, `home` or `internet`), then the ports
  your pods listen on. Your `Service` is of type `LoadBalancer`, labelled `homelab.io/exposure` with the same word, and
  takes an address from that pool. There's one such `Service` for each word. Network opens the port at the router.

## Secrets

`team` is a `SecretStore` that reads your team's secrets, `/<cluster>/<team>/<name>` in Parameter Store. An `ExternalSecret`
that names it puts one in a `Secret`. A layer of yours writes them, as `secrets-writer-<team>`.

## Look inside

Platform gives you a kubeconfig, which holds no secret: `tofu output -raw kubeconfig` in `platform/kubernetes`. It signs you
in through Entra, with [kubelogin](https://github.com/int128/kubelogin).

- **Your team reads** everything in its namespaces but Secrets.
- **Its operators change it too**, for an hour at a time: activate `<Team> Kubernetes Operators` in PIM, then
  `kubectl oidc-login clean` to sign in again with it. It's for what Git can't do. Flux puts back what you change of its own.

Nobody in a team has `exec`. To look inside a running pod, an operator adds a container of their own beside the app's:

```
echo '{"securityContext": {"runAsUser": 1000}}' > debug.json
kubectl -n <namespace> debug -it <pod> --target=<container> --profile=restricted --custom=debug.json \
  --image=docker.io/library/busybox:1.38.0 -- sh
```

It sees the app's processes, and its files under `/proc/1/root` if `runAsUser` is the app's own user. The image is yours to
choose, so the app's needs no shell. It stays listed on the pod until the pod is replaced, and what's printed in it goes to the
pod's logs. `kubectl port-forward` reaches a port of a pod from your machine.

**Neither works on a database's pods**, which are Platform's to look inside. Connect to the database through its `Service`, from
a pod your policies let through.
