# database

The database server of **Chance**: one PostgreSQL 18 server in the cluster with one database and one least-privileged
login role per service (plan DM-01, ADR-029). There is no code here: the repository is a Helm chart around the official
`postgres` image and the checks that keep it honest.

## What this repository holds

| Path | What |
|---|---|
| [`helm/Chart.yaml`](helm/Chart.yaml) | The chart `database` (appVersion = the PostgreSQL version of the image) |
| [`helm/values.yaml`](helm/values.yaml), [`values-dev.yaml`](helm/values-dev.yaml), [`values-prod.yaml`](helm/values-prod.yaml) | The settings, each with its reason in a comment |
| [`helm/values.schema.json`](helm/values.schema.json) | Refuses unknown keys, another Service name or port, an image without a digest, and anything but a key name where a password would go |
| [`helm/templates/statefulset.yaml`](helm/templates/statefulset.yaml), [`services.yaml`](helm/templates/services.yaml) | The server, its client Service `postgres` and its headless Service |
| [`.github/`](.github/) | Pipeline (the shared workflow with `build-image: false`, plus the database's own checks) and CODEOWNERS |

## The values in plain words

| Value | Setting | Why |
|---|---|---|
| Service name | `postgres`, port 5432 (the schema refuses anything else) | identity's chart fixes `jdbc:postgresql://postgres:5432/keycloak`; every service's `DATABASE_URL` uses the same host |
| Pod label | `app.kubernetes.io/name: postgres` | The egress rules of markets, trading and market-data select the database by exactly this label |
| Replicas | 1 | One small node (ADR-029, ADR-039); a replica would need streaming replication and a second disk |
| Image | `postgres:18.6-alpine` by the digest of its multi-platform index (`sha256:9ba53c7d...085b`, read 2026-11-11) | The tag of the services' compose files; a tag can move, a digest cannot |
| Server settings | `shared_buffers` 128MB, `max_wal_size` 512MB, `max_connections` 100 | Small node, small disk; WAL cannot fill the volume during a burst |
| Memory | request 384 Mi, limit 768 Mi | Below |
| CPU | request 100m, no limit | As in the service charts: a CPU limit only throttles |
| Disk | 8 GiB on the cluster's default storage class (AKS: Azure Disk CSI, Standard SSD) | Below; the claim is kept when the release is uninstalled |
| Authentication | scram-sha-256 for every TCP login (127.0.0.1 included), peer on the local socket | Set by `POSTGRES_INITDB_ARGS` when initdb runs on an empty volume |
| Security | runs as the image's `postgres` user (70), group 70, `fsGroup` 70 (changed only when the volume root differs), read-only root file system, writable mounts only for the data, `/var/run/postgresql` and `/tmp`; no capabilities, no privilege escalation, default seccomp profile, no service account token, no Service environment variables | `fsGroup` on an Azure disk has not run yet (below) |
| Shutdown | `preStop: pg_ctl stop --mode=fast --no-wait`, 60 s grace | The image's stop signal is SIGINT, which postgres already takes as a fast shutdown; the hook is a second guard in case a runtime sends SIGTERM, a "smart" shutdown that would wait for every pooled connection and end in a SIGKILL and crash recovery. A signal during a fast shutdown changes nothing |
| Pod labels | only the selector labels, `part-of` and `managed-by` on the server's Pod template | `helm.sh/chart` and the version label change with every chart bump; on the Pod they would restart the server for a change that concerns other objects |
| PodDisruptionBudget | none | Below |

### The volume's permissions

With `fsGroup` 70 and `fsGroupChangePolicy: OnRootMismatch` the kubelet changes the volume's group and permissions only
when the volume root does not match yet: on the first mount of a new, empty Azure disk (owned by root, with
`lost+found`). initdb then creates PGDATA (`/var/lib/postgresql/18/docker`) with 0700. If the root is changed by hand
later, the next mount changes every file recursively and makes PGDATA group-writable, which postgres refuses ("data
directory has invalid permissions"); the image's entrypoint sets PGDATA back to 0700 at every start, before the server
checks it. This path has only been read from the image, not run on an Azure disk: watch the log of the first start.

### Why no PodDisruptionBudget

With one replica there are only two budgets: `maxUnavailable: 1`, which lets the one Pod be evicted and so protects
nothing, and `minAvailable: 1`, which forbids evicting it, so every node drain and AKS upgrade would hang on the
database until someone deletes the budget. Neither helps. A node drain stops the database for the restart (about
10-30 s); the services' readiness checks report it and they reconnect.

## Memory and disk

The node (Standard_DS2_v2, 7 GiB, about 5.3 GiB for Pods) has 1 680 Mi requested by the services and the broker and
512 Mi set aside for PostgreSQL and Traefik together. PostgreSQL asks for **384 Mi**: `shared_buffers` 128 MB plus a
few MB per connection; with about 40 open connections (seven pools of up to 5 and Keycloak) it stays near 300-400 MB.
The request is that working set: under memory pressure the kubelet first evicts the Pods that use more than they asked
for, and evicting the database would stop every service and Keycloak. It leaves 128 Mi of the 512 Mi for Traefik. The
**768 Mi** limit covers 80 connections; above it the kernel stops the server and the StatefulSet restarts it with
crash recovery. At M1 the real use is measured (ADR-039) and the request moved. No PriorityClass: none of the charts
has one, and it is a cluster-wide object (a follow-up if evictions show up).

**Disk: 8 GiB.** Seven small databases (Keycloak's realm is tens of MB; the ledger, audit log and price history grow
by kilobytes per trade), WAL capped at 512 MB, room to grow. Azure bills a Standard SSD by size tier, and 8 GiB is one
of the smallest.

## Resize the volume

A StatefulSet's claim template cannot change in place, so a bigger disk takes three steps (the default storage class
allows expansion):

1. `kubectl patch pvc data-postgres-0 -n prod -p '{"spec":{"resources":{"requests":{"storage":"16Gi"}}}}'` and wait
   until `kubectl get pvc data-postgres-0 -n prod` shows the new size (an Azure disk may need the Pod restarted).
2. `kubectl delete statefulset postgres -n prod --cascade=orphan` (removes only the StatefulSet object; the Pod and
   the data keep running).
3. Set `persistence.size: 16Gi` in `values.yaml` and deploy; Helm creates the StatefulSet again with the new template.

A disk can grow, never shrink.

## Backups (follow-up)

Not built yet. The data lives on one Azure disk; losing it loses every service's data. The cheapest next steps, none
small enough to add without a decision: a CSI `VolumeSnapshot` of `data-postgres-0` on a schedule (Azure snapshots
are billed per GiB used), or a nightly `pg_dumpall` CronJob to Azure Blob Storage (needs a storage account and its
credential in a Secret). Either needs a restore drill before it counts.

## Update the image

Take the new tag the services' compose files use, read its index digest (`docker buildx imagetools inspect
postgres:<tag>`), set `image.tag` and `image.digest` and bump the chart version. A new major version needs
`pg_upgrade` or a dump and restore: never just a new tag.
