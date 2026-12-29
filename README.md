# database

The database server of **Chance**: one PostgreSQL 18 server in the cluster with one database and one least-privileged
login role per service (ADR-029). A service sees only its own database: its role owns it, and every right
on it, CONNECT included, is taken from everyone else, so one service's credentials cannot even open another service's
database (requirement 3). There is no code here: the repository is a Helm chart around the official `postgres` image,
a Job that creates the roles and databases, a NetworkPolicy, an access test and the checks that keep them honest. The
local equivalent, with the same names, is `infrastructure/local` (its compose file and `postgres/init`).

## What this repository holds

| Path | What |
|---|---|
| [`helm/Chart.yaml`](helm/Chart.yaml) | The chart `database` (appVersion = the PostgreSQL version of the image) |
| [`helm/values.yaml`](helm/values.yaml), [`values-dev.yaml`](helm/values-dev.yaml), [`values-prod.yaml`](helm/values-prod.yaml) | The settings, each with its reason in a comment |
| [`helm/values.schema.json`](helm/values.schema.json) | Refuses unknown keys, another Service name or port, an image without a digest, and anything but a key name where a password would go |
| [`helm/templates/statefulset.yaml`](helm/templates/statefulset.yaml), [`services.yaml`](helm/templates/services.yaml) | The server, its client Service `postgres` and its headless Service |
| [`helm/templates/setup-job.yaml`](helm/templates/setup-job.yaml), [`setup-configmap.yaml`](helm/templates/setup-configmap.yaml), [`helm/files/setup-databases.sh`](helm/files/setup-databases.sh) | The roles and databases, a Helm hook after every install and upgrade |
| [`helm/templates/networkpolicy.yaml`](helm/templates/networkpolicy.yaml) | Who may connect (on in prod) |
| [`helm/templates/tests/access-test.yaml`](helm/templates/tests/access-test.yaml), [`helm/files/check-access.sh`](helm/files/check-access.sh) | The `helm test` that logs in as every role |
| [`helm/templates/backup-cronjob.yaml`](helm/templates/backup-cronjob.yaml), [`backup-pvc.yaml`](helm/templates/backup-pvc.yaml), [`helm/files/backup.sh`](helm/files/backup.sh) | The nightly dump and its disk (on in prod) |
| [`helm/files/restore-database.sh`](helm/files/restore-database.sh), [`helm/files/tenant.sh`](helm/files/tenant.sh) | One database out of a dump, and one organization restored or removed ("Backups", "One organization") |
| [`scripts/test-setup.sh`](scripts/test-setup.sh), [`scripts/test-backup.sh`](scripts/test-backup.sh), [`scripts/test-lost-client.sh`](scripts/test-lost-client.sh), [`scripts/schema-refusals.sh`](scripts/schema-refusals.sh) | The checks that run locally and in the pipeline ("Checks") |
| [`.github/`](.github/) | Pipeline (the shared workflow with `build-image: false`, plus the database's own checks) and CODEOWNERS |

## What the chart deploys

With the prod values `helm template` renders ten objects: the **StatefulSet** `postgres` with one replica and one
8 GiB PersistentVolumeClaim (`data-postgres-0`); two **Services**, the ClusterIP `postgres` and the headless
`postgres-headless` the StatefulSet needs; the ConfigMap `postgres-setup` (the scripts and the list of roles, no
passwords); the setup **Job**, a hook; the backup's **CronJob** and its 2 GiB claim; the two **NetworkPolicies**; and the
access-test Pod, which only `helm test` creates. The dev values render the same without the NetworkPolicies and the
backup. There is no Secret (the pipeline makes it), no Ingress, no
LoadBalancer, no NodePort and no exporter sidecar.

## The values in plain words

| Value | Setting | Why |
|---|---|---|
| Service name | `postgres`, port 5432 (the schema refuses anything else) | identity's chart fixes `jdbc:postgresql://postgres:5432/keycloak`; every service's `DATABASE_URL` uses the same host |
| Pod label | `app.kubernetes.io/name: postgres` | The egress rules of markets, trading and market-data select the database by exactly this label |
| Replicas | 1 | One small node (ADR-029, ADR-039); a replica would need streaming replication and a second disk |
| Image | `postgres:18.7-alpine` by the digest of its multi-platform index (`sha256:8b91ad9f...1ce5`) | The tag of the services' compose files; a tag can move, a digest cannot. The setup Job and the access test run the same image |
| Databases and roles | tenants, payments, audit, markets, trading, market_data, keycloak; each owned by the role of the same name | The names of the local init script; market-data's are `market_data` |
| Connection limits | 10 per service role, 13 for tenants, payments and audit, 20 for keycloak, `max_connections` 100 | A bulkhead: one leaking pool cannot take the server. A service's pool holds 5 per Pod (`DATABASE_POOL_MAX`; markets, trading and market-data 4), so two Pods fit during a rolling update. The three with 13 begin an update with a canary, whose pool of 2 is still open then; Keycloak's pool stays at 15 or below ("Deploy"). A role at its limit is turned away on every database, the access test's login included, so each role needs one free connection. The render fails when the limits leave fewer than 5 of `max_connections` |
| Server settings | `shared_buffers` 128MB, `max_wal_size` 512MB, `temp_file_limit` 512MB | Small node, small disk; neither the WAL of a burst nor the sorting of one large query can fill the volume. A server whose WAL finds no room ends itself, and does not start again before the disk is larger |
| Lost clients | `tcp_keepalives_idle` 30s, `tcp_keepalives_interval` 10s, `tcp_user_timeout` 60s | When a node goes, nobody closes the connections of its Pods. The server would keep them, and their locks, for as long as Linux does: two hours for a quiet client, about a quarter of an hour for one that owes the receipt of an answer. Now both end after about a minute. The probes alone do not reach the second kind: none go out while an answer waits for its receipt. `tcp_user_timeout` also ends a client that is there but reads nothing for a minute. A restore does that while the other end of its pipe is busy, so the scripts of `helm/files/lib.sh` turn it off for themselves; a dump by hand needs `PGOPTIONS="-c tcp_user_timeout=0"` too |
| Memory | request 384 Mi, limit 768 Mi | Below |
| CPU | request 50m, no limit | It used 17m at rest in AKS; the reservations of all Pods together decide whether the cluster needs a second node. As in the service charts there is no limit: it would only throttle |
| Disk | 8 GiB on the cluster's default storage class (AKS: Azure Disk CSI, Standard SSD) | Below; the claim is kept when the release is uninstalled |
| Authentication | scram-sha-256 for every TCP login (127.0.0.1 included), peer on the local socket | Set by `POSTGRES_INITDB_ARGS` when initdb runs on an empty volume |
| Security | runs as the image's `postgres` user (70), group 70, `fsGroup` 70 (changed only when the volume root differs), read-only root file system, writable mounts only for the data, `/var/run/postgresql` and `/tmp`; no capabilities, no privilege escalation, default seccomp profile, no service account token, no Service environment variables | Run locally with Docker the same way: user 70, read-only root, the same writable mounts ("Checks"). `fsGroup` on an Azure disk has not run yet (below) |
| Shutdown | `preStop: pg_ctl stop --mode=fast --no-wait`, 60 s grace | The image's stop signal is SIGINT, which postgres already takes as a fast shutdown; the hook is a second guard in case a runtime sends SIGTERM, a "smart" shutdown that would wait for every pooled connection and end in a SIGKILL and crash recovery. A signal during a fast shutdown changes nothing |
| Pod labels | only the selector labels, `part-of` and `managed-by` on the server's Pod template | `helm.sh/chart` and the version label change with every chart bump; on the Pod they would restart the server for a change that concerns other objects |
| PodDisruptionBudget | none | Below |
| NetworkPolicy | off by default, **on in the prod values**, as for the broker | Below |
| `podAnnotations` | accepted, put on the setup Job's Pod only | The server reads the Secret only at initdb, so nothing that changes with a password may restart it |

### The volume's permissions

With `fsGroup` 70 and `fsGroupChangePolicy: OnRootMismatch` the kubelet changes the volume's group and permissions only
when the volume root does not match yet: on the first mount of a new, empty Azure disk (owned by root, with
`lost+found`). initdb then creates PGDATA (`/var/lib/postgresql/18/docker`) with 0700. If the root is changed by hand
later, the next mount changes every file recursively and makes PGDATA group-writable, which postgres refuses ("data
directory has invalid permissions"); the image's entrypoint sets PGDATA back to 0700 at every start, before the server
checks it. In AKS the server has run on an Azure disk since 25 December 2026, restarts included.

### Why no PodDisruptionBudget

With one replica there are only two budgets: `maxUnavailable: 1`, which lets the one Pod be evicted and so protects
nothing, and `minAvailable: 1`, which forbids evicting it, so every node drain and AKS upgrade would hang on the
database until someone deletes the budget. Neither helps. A node drain stops the database for the restart (about
10-30 s); the services' readiness checks report it and they reconnect.

### The NetworkPolicy

Port 5432, and only from the Pods whose label `app.kubernetes.io/name` is one of `databases[].app` (tenants, payments,
audit, markets, trading, market-data, identity: their chart names, which their charts put on their Pods) and from this
release's setup Job, access test and backup. Nothing from another namespace, nothing from the gateway, nothing from outside. It
takes a network policy engine to be enforced; in our AKS cluster that is Cilium. The CONNECT rights isolate the services
either way. The server may connect to nothing itself, and the three Pods that hold the superuser's password only to the
server and to DNS (`postgres-clients`).

## The Secret

The chart never creates a Secret and knows only the names of its keys. The workflow `cluster` of the repository
[`deployments`](https://github.com/RSO-ekipa10/deployments) makes `database-env` from the organization secret
**`DATABASE_ENV`**, one `KEY=value` line per key, each value a long random password:

| Key | For |
|---|---|
| `POSTGRES_PASSWORD` | The superuser `postgres`: initdb on an empty volume, and the setup Job's login |
| `TENANTS_DB_PASSWORD`, `PAYMENTS_DB_PASSWORD`, `AUDIT_DB_PASSWORD`, `MARKETS_DB_PASSWORD`, `TRADING_DB_PASSWORD`, `MARKET_DATA_DB_PASSWORD` | Each service's role |
| `KEYCLOAK_DB_PASSWORD` | The role `keycloak` of identity |
| a `<NAME>_PASSWORD` per extra role, if any | The extra roles (below) |

A service gets the same password in its own Secret (`<service>-env`), inside its `DATABASE_URL`, so it never sees
another service's password or this Secret:

```
DATABASE_URL=postgres://tenants:<the value of TENANTS_DB_PASSWORD>@postgres:5432/tenants
```

identity gets `KC_DB_USERNAME=keycloak` and `KC_DB_PASSWORD=<the value of KEYCLOAK_DB_PASSWORD>` next to its fixed
`KC_DB_URL`. Inside a URL, characters like `@`, `:` or `/` would need percent-encoding; random letters and digits
avoid the question.

## Roles and databases (the setup Job)

After every install and upgrade a hook Job runs [`setup-databases.sh`](helm/files/setup-databases.sh) as the superuser
against `postgres:5432`. It waits up to 2 minutes for the server, then works through `roles.conf`, which the chart
renders from `databases` (one line per login role, key names only):

- a missing role is created; every run sets its password from the Secret again, its connection limit and
  `NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS`;
- a missing database is created with the service's role as its owner; every run sets the owner again and revokes all
  rights on it from PUBLIC, and does the same for the maintenance database `postgres` and for `template1`;
- an extra role gets `CONNECT` on its service's database and nothing else.

Nothing is ever dropped: a service taken out of the values keeps its role and database until someone drops them by
hand. Passwords reach psql through the environment (`\getenv`), never as an argument; the session turns statement
logging off and errors are terse, so no password ends up in a log. The Job stays in the namespace until the next
deploy so its log can be read; when it fails, the deploy fails and the version is taken back.

### Extra login roles

A service may have more login roles than its owner, for example trading's runtime role that may only `INSERT` and
`SELECT` on `ledger_events` while the owner runs the migrations (ADR-056):

```yaml
  - name: trading
    role: trading
    ...
    extraRoles:
      - name: trading_app
        passwordKey: TRADING_APP_DB_PASSWORD
        connectionLimit: 5
```

The Job creates `trading_app` as a plain login with its password from the Secret and lets it connect to `trading`,
nothing more. trading's own migrations, run as the owner, grant it the rest (`GRANT USAGE ON SCHEMA ...`,
`GRANT SELECT, INSERT ON ... ledger_events`, default privileges for new schemas). Put its key into `DATABASE_ENV`
before the deploy. None are configured today.

### Add a service

Add an entry to `databases` (database, role, key, the label of its Pods, limit), add the key to `DATABASE_ENV` and
deploy. The access test checks the new role right away.

## Memory and disk

The node (Standard_DS2_v2, 7 GiB, about 5.3 GiB for Pods) has 1 680 Mi requested by the services and the broker and
512 Mi set aside for PostgreSQL and Traefik together. PostgreSQL asks for **384 Mi**: `shared_buffers` 128 MB plus a
few MB per connection; with about 40 open connections (seven pools of up to 5 and Keycloak) it stays near 300-400 MB.
The request is that working set: under memory pressure the kubelet first evicts the Pods that use more than they asked
for, and evicting the database would stop every service and Keycloak. It leaves 128 Mi of the 512 Mi for Traefik. The
**768 Mi** limit covers about 90 connections; above it the kernel stops the server and the StatefulSet restarts it with
crash recovery. At M1 the real use is measured (ADR-039) and the request moved. No PriorityClass: none of the charts
has one, and it is a cluster-wide object (a follow-up if evictions show up).

**Disk: 8 GiB.** Seven small databases (Keycloak's realm is tens of MB; the ledger, audit log and price history grow
by kilobytes per trade), WAL capped at 512 MB, room to grow. Azure bills a Standard SSD by size tier, and 8 GiB is one
of the smallest.

## Connection budget

How many connections are in use at once follows from Little's law: L = λ × W, the transactions that arrive per second times
the seconds each of them holds its connection. Measured in AKS on 26 December 2026 over 66 seconds, while eight visitors a
second looked up a shared market (which asks markets) and the services did what they always do (outbox, events):

| Role | λ, transactions a second | W, ms | L, in use at once | Open | One pool of 5 is full at |
|---|---|---|---|---|---|
| markets | 17 | 1.1 | 0.02 | 5 | 4 700 a second |
| payments | 23 | 1.6 | 0.04 | 2 | 3 000 a second |
| trading | 11 | 1.0 | 0.01 | 1 | 4 900 a second |
| tenants | 5 | 1.4 | 0.01 | 1 | 3 500 a second |

audit and Keycloak had two transactions each in that time, too few to say anything; market-data was not installed yet. W is what
PostgreSQL counts for a transaction, waits for the next statement included (`active_time` and `idle_in_transaction_time` in
`pg_stat_database`, 0.03 to 0.65 ms), plus 1 ms for the way between the Pod and the server, which is an assumption.

- **Load does not fill the pools.** The gateway lets one address make 50 requests a second at each of its two Traefik Pods.
  At 2.4 transactions a request that is 240 a second in markets, a quarter of one connection. Twenty such clients at once
  would fill the pool of one Pod, and the node's processor is at its end long before.
- **A slow database does.** When every transaction takes a second (a lock, a disk that is out of credits), five a second are
  enough. That is why the services limit how long a statement may take and how long a request waits for a connection.
- **The limits of the roles** follow from the Pods, not from the load. During an update two Pods of a service run, 2 × 5 = 10
  (2 × 4 in markets, trading and market-data, whose two Pods always run).
  tenants, payments and audit begin with a canary that has a pool of 2, and the access test needs one: 13. A third Pod
  needs a higher limit or smaller pools first. All limits together are 89, and the 5 that the templates insist on leaving
  free are for the superuser.

## Rotate a password

- **A service's role:** put the new value into `DATABASE_ENV` and into the service's own Secret (its `DATABASE_URL`),
  deploy the database (the Job applies the value), then the service. Between the two deploys that service's new
  connections fail; the open ones keep working.
- **The superuser:** the Job logs in with the password in the Secret, so the server changes first and the Secret
  second. `kubectl exec -it -n prod postgres-0 -- psql -U postgres -c '\password postgres'` (peer login on the socket)
  asks twice for the new value. Keep the `-it`: without a terminal psql reads two empty answers and **removes** the
  superuser's password, and still exits 0 (tried with the pinned image). Then try the new value over TCP:
  `kubectl exec -it -n prod postgres-0 -- psql -h 127.0.0.1 -U postgres -c 'SELECT 1'` must ask for it and print 1.
  Only then put the same value into `DATABASE_ENV` and deploy.

## Resize the volume

A StatefulSet's claim template cannot change in place, so a bigger disk takes three steps (the default storage class
allows expansion):

1. `kubectl patch pvc data-postgres-0 -n prod -p '{"spec":{"resources":{"requests":{"storage":"16Gi"}}}}'` and wait
   until `kubectl get pvc data-postgres-0 -n prod` shows the new size (an Azure disk may need the Pod restarted).
2. `kubectl delete statefulset postgres -n prod --cascade=orphan` (removes only the StatefulSet object; the Pod and
   the data keep running).
3. Set `persistence.size: 16Gi` in `values.yaml` and deploy; Helm creates the StatefulSet again with the new template.

A disk can grow, never shrink.

## Backups

Every night at 02:30 UTC the CronJob `postgres-backup` writes the whole server, roles included, into one compressed
file on a disk of its own (claim `postgres-backup`): `chance-<UTC time>.sql.gz`, the newest seven. A dump gets that
name only once it is complete, and old ones go only after a new one is there. The files hold everybody's data and the
roles' password hashes, so only the backup's Pod and a restore Pod ever mount the claim.

They protect against a bad migration, a deletion or a broken data disk. They do not protect against losing the
cluster or the region (a copy in Blob Storage is a follow-up), and up to a day of data is lost with a restore.

A dump now, and what is there:

```bash
kubectl create job --from=cronjob/postgres-backup postgres-backup-manual -n prod
kubectl logs -n prod job/postgres-backup-manual     # "wrote chance-... (...)"
```

### Restore

Everything starts from a Pod with the scripts and the dumps. It is no part of the chart; apply it, work in it with
`kubectl exec -it -n prod postgres-restore -- sh`, delete it. The labels let it through the NetworkPolicy, and the
settings are the ones the CronJob's Pod has.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: postgres-restore
  namespace: prod
  labels:
    app.kubernetes.io/name: postgres
    app.kubernetes.io/instance: database
    app.kubernetes.io/component: backup
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  enableServiceLinks: false
  securityContext: { runAsNonRoot: true, runAsUser: 70, runAsGroup: 70, fsGroup: 70, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: restore
      image: postgres:18.7-alpine@sha256:<the digest in values.yaml>
      command: ["sleep", "7200"]
      env:
        - { name: PGHOST, value: postgres }
        - { name: SUPERUSER, value: postgres }
        - { name: SUPERUSER_PASSWORD_KEY, value: POSTGRES_PASSWORD }
        - { name: HOME, value: /tmp }
      resources: { requests: { cpu: 10m, memory: 32Mi }, limits: { memory: 256Mi } }
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
      volumeMounts:
        - { name: setup, mountPath: /etc/postgres-setup, readOnly: true }
        - { name: secrets, mountPath: /run/secrets/database, readOnly: true }
        - { name: backup, mountPath: /backup, readOnly: true }
        - { name: tmp, mountPath: /tmp }
  volumes:
    - { name: setup, configMap: { name: postgres-setup } }
    - { name: secrets, secret: { secretName: database-env, defaultMode: 0440 } }
    - { name: backup, persistentVolumeClaim: { claimName: postgres-backup } }
    - { name: tmp, emptyDir: {} }
```

**One database.** `sh /etc/postgres-setup/restore-database.sh /backup/chance-<time>.sql.gz payments` puts it into the
new database `restore_check`, next to the live one. Look at it, and leave psql again. Without the password from the
Secret's file psql asks for one:

```bash
export PGUSER=postgres PGPASSWORD="$(cat /run/secrets/database/POSTGRES_PASSWORD)"   # once in the restore Pod
psql -d restore_check
```

Then `sh /etc/postgres-setup/replace-database.sh payments` puts it in the place of the live one, which stays beside it as
`payments_old`. The service may run on, and it has to: scaled to zero, Argo CD would bring it back within a minute. The
script lets nobody into either database while it changes the names, about a second. Names, owner and rights change together
or not at all, so after an error or Ctrl-C the service has its database back, and the script can simply run again.

Then delete the Pods of the service. It finds the new database by itself, but only a start brings an older one up to its
newest migration, and Keycloak keeps its realm in memory: until its restart nobody can log in, although it says that it is
ready.

`payments_old` has what was written since the backup, and nothing else has. `replace-database.sh payments back` puts it in its
place again, and the restored one is `restore_check` then. Drop it only when nobody needs it any more. It is closed; to look
into it first: `ALTER DATABASE payments_old ALLOW_CONNECTIONS true`.

**The whole server.** On a new disk Argo CD's sync makes the roles and empty databases first, with the passwords of the
Secret, and the services start to fill them. Then replace one after the other, from the same dump:

```bash
for database in tenants payments audit markets trading market_data keycloak; do
  sh /etc/postgres-setup/restore-database.sh /backup/chance-<time>.sql.gz $database &&
    sh /etc/postgres-setup/replace-database.sh $database || { echo "stopped at $database"; break; }
done
```

When it stops, drop `restore_check` if it is there, and run the loop again with the databases that are left: those with a
`<name>_old` beside them are done.

Now delete the Pods of `identity`, and when it is ready those of the services. Before that no login works.

Into an empty server that nobody else reaches, the whole dump goes in at once. The superuser is there already, so its line is
left out; the passwords are then the ones of the dump.

```bash
gunzip -c chance-<time>.sql.gz | grep -v '^CREATE ROLE postgres;$' | psql -X -v ON_ERROR_STOP=1 -U postgres -d postgres
```

The services keep events and their effects apart: a database from last night does not know what the others did since.
Restore all of them from the same dump, unless only one lost its data.

**When only one went back**, it has to read the events since the dump again. The broker has them for 30 days, but it knows
them as handled: a deposit of this morning would be paid in `payments` and never reach the balance in `trading`, without a line
in any log. So once `replace-database.sh` is through, delete the readers (durable consumers) of that service, before its Pods.
It makes them again within a minute and reads from the first event on; what the restored database has already, its inbox
turns away. The Pod of the service has all that it takes:

```bash
service=trading   # or payments, audit, markets, market-data; tenants and identity read no events
streams=          # all it reads; for market-data taken back with trading "MARKETS TENANTS", see below
kubectl exec -n prod deploy/$service -- node --input-type=module -e '
import { connect } from "@nats-io/transport-node";
import { jetstreamManager } from "@nats-io/jetstream";
const [service, ...only] = process.argv.slice(1);
const nc = await connect({ servers: process.env.NATS_URL });
const { streams, consumers } = await jetstreamManager(nc);
for await (const { config } of streams.list()) {
  if (only.length > 0 && !only.includes(config.name)) continue;
  for await (const { name } of consumers.list(config.name))
    if (name === service || name.startsWith(service + "-")) console.log(config.name, name, await consumers.delete(config.name, name));
}
await nc.close();' "$service" $streams
```

What the service itself did since the dump stays lost: its trades, or the payments that only it knew. A market made since then
is unknown to `markets`, while trading still holds its stakes, and nobody can resolve it. Copy such rows from `markets_old`
before you drop it.

**`trading` takes `market_data` with it.** trading gives out the numbers of its trades since the dump a second time, and
market-data would take the new trades for old ones. So take both back from the same dump:

1. Pause trading (`ORDERS_ENABLED: "false"` in its runtime settings, no restart). A trade between the two replacements would be
   lost to market-data.
2. Restore and replace `trading`, then `market_data`.
3. Delete the readers of `trading`, and those of `market-data` with `streams="MARKETS TENANTS"` only. Its reader of the stream
   TRADING has to stay where it is: read from the first event on, that stream has the trades that trading has forgotten.
4. Empty the stream TRADING. Otherwise it keeps the forgotten trades for 30 days, and should market-data ever read it from the
   first event on, because its reader was deleted for another reason or got lost, they would count as real ones. While a reader
   still has something to read, the command says so and changes nothing.
5. Delete the Pods of both, and let trading go on.

```bash
kubectl exec -n prod deploy/market-data -- node --input-type=module -e '
import { connect } from "@nats-io/transport-node";
import { jetstreamManager } from "@nats-io/jetstream";
const nc = await connect({ servers: process.env.NATS_URL });
const { streams, consumers } = await jetstreamManager(nc);
let left = 0;
for await (const { name, num_pending, num_ack_pending } of consumers.list("TRADING")) {
  left += num_pending + num_ack_pending;
  if (num_pending + num_ack_pending > 0) console.log(name, "has", num_pending + num_ack_pending, "events to read: run this again later");
}
if (left === 0) console.log("events deleted:", (await streams.purge("TRADING")).purged);
await nc.close();'
```

A restore of `audit` or `payments` alone within the next 30 days then misses what trading said before this.

**When `tenants` alone went back**, the others know more than it does. It has forgotten suspensions, and a new one would count from
the old number, which markets and trading ignore as out of date: tenants says "suspended", and the organization trades on. It has
forgotten the people who joined since, whose roles stay in Keycloak. Take both from the database before, if it can be read:

```bash
psql -d postgres -c 'ALTER DATABASE tenants_old ALLOW_CONNECTIONS true'
psql -d tenants_old -c "COPY (SELECT id, status, status_version, suspended_at, suspended_reason FROM shared.tenants) TO stdout" |
  psql -d tenants --single-transaction -v ON_ERROR_STOP=1 \
    -c "CREATE TEMP TABLE newer (id uuid, status text, status_version integer, suspended_at timestamptz, suspended_reason text)" \
    -c "COPY newer FROM stdin" \
    -c "UPDATE shared.tenants t SET status = n.status, status_version = n.status_version, suspended_at = n.suspended_at,
          suspended_reason = n.suspended_reason FROM newer n WHERE n.id = t.id AND n.status_version > t.status_version"
psql -d tenants_old -c "COPY (SELECT tenant_id, user_id, role, joined_at, updated_at FROM shared.memberships) TO stdout" |
  psql -d tenants --single-transaction -v ON_ERROR_STOP=1 -c "CREATE TEMP TABLE newer (LIKE shared.memberships)" \
    -c "COPY newer FROM stdin" \
    -c "INSERT INTO shared.memberships SELECT n.* FROM newer n JOIN shared.tenants t ON t.id = n.tenant_id
          ON CONFLICT (tenant_id, user_id) DO UPDATE SET role = EXCLUDED.role, updated_at = EXCLUDED.updated_at"
```

If it cannot be read, raise every number (`UPDATE shared.tenants SET status_version = status_version + 1000`), suspend and reactivate
once more what has changed since the dump, and compare the members of each organization in Keycloak with the list in the web
app. Organizations made since the dump are lost to tenants either way: the other services and Keycloak still have them.

Do not delete the readers after a restore of the whole server: there all databases are of nearly the same moment, and the later
events would tell each of something that the others have forgotten. Nearly: the dump takes one database after the other, some
seconds apart, so the last trades before it may be missing in the audit log and in market_data.

**After every restore** remove again whoever has left since the dump ("One organization"): their data is back.

After `keycloak` or `tenants`, let tenants bring the accounts up to date with its own memberships: two statements in its README, under the
daily check, do so at once. Without them it happens within a day.

| Restore drill | Where | What was compared | Took |
|---|---|---|---|
| 2026-12-22 | `scripts/test-backup.sh`, two servers in Docker | rows, owners and rights of one database, one organization and the whole server | seconds, with a few thousand rows |
| 2026-12-28 | `scripts/test-backup.sh`, in Docker | one database put in the place of the live one while its service went on asking; then all seven, one after the other | about a second each |
| 2026-12-26 | AKS: a dump taken by the CronJob's own Job (188 KB), `tenants` restored from it beside the live one | rows of all six tables, equal | 10 s for the dump, 0.9 s for the restore |
| 2026-12-28 | AKS: one organization, whose deposit and withdrawal had been deleted from `payments`, taken back from a dump made just before, then removed from all six services | the two rows, equal; the number of rows in the 152 tables of the other organizations, unchanged | 2.2 s for the restore, a second for the removal |

## One organization

The services keep an organization (a tenant) in a schema of its own, `tenant_<id without dashes>`, and in the rows of
their shared tables that have a `tenant_id`. [`tenant.sh`](helm/files/tenant.sh) works with exactly those, in one
transaction per database, and leaves everybody else's data alone. Both commands run in the restore Pod.

**Restore it** as it was in a dump, for example after somebody deleted its data by mistake. For each service that lost
something:

```bash
sh /etc/postgres-setup/restore-database.sh /backup/chance-<time>.sql.gz payments
sh /etc/postgres-setup/tenant.sh restore <tenant id> payments
psql -d postgres -c 'DROP DATABASE restore_check'
```

Whatever the organization did in that service since the dump is gone, so take all services back to the same dump when
credits are involved, or the ledger and the payments disagree. Suspend the organization first: it stays suspended through
the restore, whatever the dump says, since a service learns that from an event that does not come a second time. Only where
the organization was gone altogether does the status of the dump return. After a dump older than
the last deploy restart the service, which brings the schema up to date. A dump from before a change of a shared table
does not fit any more; the script then changes nothing and says so.

**Remove it** when an organization leaves:

1. Its admins close and resolve every market, one without a result as `INVALID`: that gives the stakes back. In a
   suspended organization nobody can, and what is still in a market then would be deleted with it.
2. An admin exports the audit log (the web app, "Export"); the export is theirs.
3. The platform admin suspends it (`POST /v1/tenants/<id>/suspend`), with the reason. From here on nobody can trade.
   Members can still withdraw credits, so wait until they have.
4. `sh /etc/postgres-setup/tenant.sh remove <tenant id>` deletes it from every service's database and prints how many
   tables and rows went and when. It refuses an organization that is not suspended, or while a service has not read its last
   status change: that event would make the schema again. "does not know the tenant" in a first run means that the service has
   not even read that it exists; run it again once it has. Keep the output: it is the record of the deletion. Its row in
   `tenants` stays, suspended, so the name is not given out again.
5. Delete the organization in Keycloak (realm `chance`, Organizations, the one named by the id). The users stay: they
   may belong to others.
6. The rest goes by itself: events leave the broker and the services' outboxes after `STREAM_MAX_AGE_DAYS` (30 days),
   the dumps after seven newer ones: a week when the cluster runs every night, longer when it does not. What a restore has
   left goes by hand (`<database>_old`, `restore_check`). Events hold ids and no names or addresses of people, but the name
   of the organization and what its members wrote: the questions of its markets, the reason of the suspension.

Do not reactivate it afterwards: markets and trading would begin new, empty books for it, and the other services know nothing of
it any more.

## Deploy

A push to `main` releases the commit: the pipeline writes it into the repository
[`deployments`](https://github.com/RSO-ekipa10/deployments), and Argo CD applies the chart in the namespace `prod`, waits for
the server, runs the setup Job and then the access test. The hooks stand in the chart twice, for Helm and for Argo CD,
which ignores Helm's once a chart has one of its own. A version whose Job or test fails is taken back. The disks stay
whatever happens to a release: `deployments` never deletes what this chart has made.

The claim of the backups is mounted at night only, so it stays "Pending" until the first backup; that is normal.

Before the first deploy:

1. Create the organization secret `DATABASE_ENV` with every key of "The Secret", visible to `deployments`.
2. The order does not matter: identity and the services wait for their database.
3. Give each service's Secret its `DATABASE_URL` with the host `postgres` and its own password; identity gets
   `KC_DB_USERNAME=keycloak` and `KC_DB_PASSWORD`.
4. Keep identity's Keycloak pool at 15 or below (`KC_DB_POOL_MAX_SIZE`; Keycloak's default is 100), under the role's
   limit of 20, so the access test, an admin session and a second Keycloak Pod during a rollout still get a connection.

## Checks

| Check | Command | What it shows |
|---|---|---|
| Lint | `helm lint helm --namespace prod --strict` (and with `-f helm/values-dev.yaml`, `-f helm/values-prod.yaml`) | The chart renders with every values file |
| Kubernetes schemas | `helm template database helm --namespace prod -f helm/values-<dev/prod>.yaml \| kubeconform -strict -summary -kubernetes-version 1.35.0` | dev 6 and prod 10 objects, all valid for the cluster's version |
| Rules of the database | in [`chart-ci.yml`](.github/workflows/chart-ci.yml) | The Service is `postgres`, nothing is exposed outside the cluster, one replica on a claim, every image by digest, no Secret rendered, the setup and test hooks exist, prod renders the NetworkPolicy and the backup with a claim that outlives the release, dev no backup |
| Schema refusals | `scripts/schema-refusals.sh` | 25 cases: what must be refused is, what the workflow passes is accepted |
| Backup and restore | `scripts/test-backup.sh` | Seven complete dumps stay, also when a later backup fails; one database comes back with its rows and owner, and takes the place of the live one while its service goes on asking; one organization comes back while the others keep what they wrote since, or nothing changes when a part cannot be read; one organization is removed everywhere, only when suspended; the whole dump restores into an empty server, and database by database into one that the setup Job has prepared |
| Lost clients | `scripts/test-lost-client.sh` | Two clients that hold a lock are cut from the network: the quiet one's is free after about 60 s, that of the one with an answer on its way after about 70 s, and a third client that is quiet but still there keeps its own. Without the settings all are still held after 77 s. A fourth reads through `lib.sh`, stops for 75 s and still gets all of its 300 000 rows |
| Setup Job and access test | `scripts/test-setup.sh` | The first run creates 8 roles (with `trading_app` of `scripts/test-values.yaml`) and 7 databases, the second creates and changes nothing; every role reaches its own database and is refused on the 8 others (the other service databases, `postgres`, `template1`); a rotated password is refused until the next run and works after it, and the old one stops working; the fast stop (the preStop command, then the image's SIGINT) exits 0 and the server starts again on its data |

`scripts/test-setup.sh` takes the image, the server's arguments and environment and the preStop command from the
rendered StatefulSet, and the scripts from the rendered ConfigMap; server and clients run as user 70 on a read-only
root file system with the chart's writable mounts. The passwords are random per run and deleted with the containers.
It uses a Docker volume, so `fsGroup` and the first mount of an Azure disk are not covered ("The volume's
permissions"). The pipeline runs every check above on each pull request.

## Update the image

Take the new tag the services' compose files use, read its index digest (`docker buildx imagetools inspect
postgres:<tag>`), set `image.tag` and `image.digest`, bump the chart version and run `scripts/test-setup.sh`. A new
major version needs `pg_upgrade` or a dump and restore: never just a new tag.

## Follow-ups

1. A copy of the dumps outside the cluster (Blob Storage).
2. A metrics exporter for the monitoring namespace (connections per role, database sizes), if the dashboards need one.
3. Azure Database for PostgreSQL (ADR-029: B1ms, 50 connections) would change only the Secrets and the host. The setup
   script works against it as it is, except that its admin is no superuser, so attributes such as `NOBYPASSRLS` may
   need another way.
