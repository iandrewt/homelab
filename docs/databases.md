# Databases

A team has a Postgres by saying so in its own [namespace](namespaces.md). Platform decides how one is run, and keeps its
backups: snapshots, going back to an earlier moment and deleting old backups are yours to do.

## Ask for somewhere to back up to

It's `backups`, on the namespace's line in the cluster's file:

```yaml
namespaces:
  netbox: { team: network, backups: [mimir] }
```

- **A NAS**, by its name in [`nas/`](../tofu/platform/storage/nas), is what to use unless you've a reason not to. It sends its
  copy offsite once a day, so losing the house can lose the last day.
- **`aws`** is for a database that can't lose that day.

Platform then applies `platform/aws/kubernetes`, `platform/storage` for a NAS, and `platform/kubernetes`, in that order. A
NAS also needs a user made by hand first, `<cluster>-<namespace>`, with no password and no SMB.

## Make the database

```yaml
apiVersion: homelab.io/v1alpha1
kind: Postgres
metadata:
  name: main
spec:
  version: 18
  storage: 2Gi
  backup:
    to: mimir
```

| | | Unless you say |
| --- | --- | --- |
| `version` | Postgres' major version. Minor ones arrive by themselves, a copy first | |
| `storage` | each instance's disk. It can grow and never shrink, and holds the log while backups can't be reached | |
| `memory` | what each instance may use | 512Mi |
| `instances` | one takes writes, the rest are copies ready to take over: 1 to 3. Two never share a node, so a drain leaves one until the node's back | 2 |
| `backup.to` | one of the namespace's `backups` | |
| `backup.keep` | how far back you can go, in days, weeks or months: `30d` | 30d |
| `restore` | [what to start from](#go-back-to-an-earlier-moment) | an empty database |

`kubectl get postgres` says how it is:

- **Ready**: it takes connections.
- **Backed Up**: its log is being archived and its last backup worked. It's false until the first one has.
- **Server**: the name its backups are under. Write it down before you delete a database you might want back.

One that stays at `Setting up primary` has probably run out of the namespace's quota, which `kubectl describe resourcequota` shows. An
instance counts for its `memory` and another 512Mi, for what sends its backups.

## Connect to it

Your app connects to `main-rw`, port 5432, as the user and to the database in the Secret `main-app`. That password is a
stopgap: once workloads have an identity of their own, they'll sign in with that. Let the app through with a policy of yours:

```yaml
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: database
spec:
  endpointSelector:
    matchLabels: { cnpg.io/cluster: main }
  ingress:
    - fromEndpoints:
        - matchLabels: { app.kubernetes.io/name: netbox }
      toPorts:
        - ports: [{ port: "5432" }]
```

The app's own policy allows it out to the same label. No pod of yours can carry that label, since it's what lets a database
reach its backups.

## Take a snapshot

A backup is taken each night at 16:00 UTC. For one now, before an upgrade say:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: before-upgrade
spec:
  cluster: { name: main }
  method: plugin
  pluginConfiguration: { name: barman-cloud.cloudnative-pg.io }
```

It expires as the nightly ones do.

## Go back to an earlier moment

A restore is a new database beside the old one, or after it's gone. `from` is the old one's **Server**, and its backups have to be
where this one's `backup.to` is:

```yaml
apiVersion: homelab.io/v1alpha1
kind: Postgres
metadata:
  name: main-restored
spec:
  version: 18
  storage: 2Gi
  backup:
    to: mimir
  restore:
    from: main-5516b160
    at: "2026-12-30 06:00:00+00"
```

Leave `at` out for the latest there is. Postgres stops at a moment only once it finds something written after it, so leave it out
too if nothing was. The last five minutes may not have been archived yet. If it says it's unrecoverable, delete it and make it again with another `at`.

`restore` is read once. Point the app at `main-restored-rw`, and delete the old one when you're happy.

## Keep one for longer, or delete one early

That's Barman's own tool, in a pod of yours. The label lets it reach the backups. This one lists them:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: barman
  labels: { homelab.io/backups: "true" }
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 26
    seccompProfile: { type: RuntimeDefault }
  volumes:
    - name: backups
      secret:
        secretName: backups-mimir
        items: [{ key: roots.pem, path: roots.pem }]
  containers:
    - name: barman
      image: ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.16.0
      command: [barman-cloud-backup-list]
      args:
        - --endpoint-url=https://s3.au1.sys.titmuss.zone
        - --addressing-style=path
        - s3://au1-k8s-shared-netbox/postgres
        - main-5516b160
      env:
        - { name: AWS_REGION, value: au1 }
        - { name: AWS_CA_BUNDLE, value: /backups/roots.pem }
        - name: AWS_ACCESS_KEY_ID
          valueFrom: { secretKeyRef: { name: backups-mimir, key: access-key-id } }
        - name: AWS_SECRET_ACCESS_KEY
          valueFrom: { secretKeyRef: { name: backups-mimir, key: secret-access-key } }
      volumeMounts:
        - { name: backups, mountPath: /backups, readOnly: true }
      securityContext:
        allowPrivilegeEscalation: false
        capabilities: { drop: [ALL] }
```

- **To keep one**: `barman-cloud-backup-keep`, with `--target=standalone` before the store and the backup's ID after the server.
  `--release` in its place lets it expire again.
- **To delete one**: `barman-cloud-backup-delete`, with `--backup-id=<ID>` before the store.

**Deleting a database leaves its backups where they are, and nothing expires them any more**, so delete those too once you're
sure. Whoever operates the namespace can delete every backup it has. What's left after a mistake is Platform's snapshots of the NAS,
hourly for two weeks, or in AWS the deleted files, for 30 days.
