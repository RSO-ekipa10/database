#!/usr/bin/env bash
# Runs the chart's backup, restore and tenant scripts against a throwaway PostgreSQL in Docker, with the image, the
# scripts and the environment of the rendered chart, as user 70 on a read-only root file system. It checks that
#   1. a backup leaves the newest seven complete dumps, and a failing one leaves the old ones alone;
#   2. one database of a dump comes back next to the live one, with its data and its owner, and takes its place while the
#      service goes on asking;
#   3. one tenant comes back into the live database, suspended or not as it is now, and what the others wrote since the
#      backup stays;
#   4. one tenant can be removed from every database, only when suspended, and nothing of the others goes with it;
#   5. the whole dump restores into an empty server, and database by database into one that the setup Job has prepared.
# The tables are the parts the scripts rely on: shared.tenant_registry, a schema per tenant, and tenants' own tables.
#
# Needs docker, helm and python3 with PyYAML. CPUS (default 1) caps each container.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
server=${NAME:-database-backup-test}
cpus=${CPUS:-1}
work=$(mktemp -d)

finish() {
  docker rm -f "$server" "$server-empty" "$server-new" > /dev/null 2>&1 || true
  # The dumps belong to user 70.
  docker run --rm -v "$work:/work" "$image" rm -rf /work/backup > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap finish EXIT
chmod 0755 "$work"

say() { printf '\n--- %s\n' "$*"; }
die() {
  echo "FAIL: $*" >&2
  exit 1
}
same() { [[ "$2" == "$3" ]] || die "$1: expected \"$3\", got \"$2\""; }

say "render the chart and take out what the Pods run"
helm template database "$root/helm" --namespace prod -f "$root/helm/values-prod.yaml" -f "$root/scripts/test-values.yaml" > "$work/render.yaml"
python3 "$root/scripts/extract_render.py" "$work/render.yaml" "$work"
image=$(< "$work/image")
mapfile -t server_args < "$work/server-args"
superuser=$(sed -n 's/^POSTGRES_USER=//p' "$work/server.env")
superuser_file=$(sed -n 's/^POSTGRES_PASSWORD_FILE=//p' "$work/server.env")
mkdir -m 0755 "$work/secrets" "$work/wrong"
for key in "$(basename "$superuser_file")" $(awk '!/^#/ && NF { print $4 }' "$work/setup/roles.conf"); do
  head -c 30 /dev/urandom | base64 | tr -d '/+=\n' > "$work/secrets/$key"
done
echo wrong > "$work/wrong/$(basename "$superuser_file")"
mkdir -m 0777 "$work/backup"

start() {
  docker run -d --name "$1" --cpus "$cpus" --user 70:70 --read-only \
    --tmpfs /var/run/postgresql:uid=70,gid=70,mode=0775 --tmpfs /tmp:uid=70,gid=70,mode=1777 --tmpfs /var/lib/postgresql:uid=70,gid=70 \
    -v "$work/secrets:$(dirname "$superuser_file"):ro" --env-file "$work/server.env" "$image" "${server_args[@]}" > /dev/null
  for _ in $(seq 90); do
    docker exec "$1" pg_isready -q -h 127.0.0.1 && return 0
    sleep 1
  done
  docker logs --tail 30 "$1"
  die "$1 did not get ready"
}
# A script of the ConfigMap as the backup's Pod would run it: client <secrets> <script> <argument>...
client() { # ON names another server than the usual one, STUBS a folder with programs that come before the real ones
  local secrets=$1 script=$2 more=()
  shift 2
  # With an init, or the script would be process 1, which no signal ends.
  if [[ -n ${STUBS:-} ]]; then more=(--init -v "$STUBS:/stubs:ro" -e "PATH=/stubs:/usr/local/bin:/usr/bin:/bin"); fi
  docker run --rm "${more[@]}" --cpus "$cpus" --user 70:70 --read-only --tmpfs /tmp:uid=70,gid=70,mode=1777 \
    --network "container:${ON:-$server}" -v "$work/setup:/etc/postgres-setup:ro" -v "$secrets:/run/secrets/database:ro" -v "$work/backup:/backup" \
    --env-file "$work/backup.env" -e PGHOST=127.0.0.1 -e BACKUP_DIR=/backup "$image" sh "/etc/postgres-setup/$script" "$@"
}
refused() {
  local why=$1 text=$2
  shift 2
  if client "$@" > "$work/refused" 2>&1; then die "not refused: $why"; fi
  grep -q "$text" "$work/refused" || die "$why: refused for another reason: $(cat "$work/refused")"
  echo "refused: $why"
}
# As the superuser over the socket: query <server> <database> <statement>
query() { docker exec "$1" psql -X -q -At -v ON_ERROR_STOP=1 -U "$superuser" -d "$2" -c "$3"; }
dumps() { docker run --rm --user 70:70 -v "$work/backup:/backup:ro" "$image" sh -c 'cd /backup && ls -A'; }

say "a server with the chart's databases and two tenants"
start "$server"
client "$work/secrets" setup-databases.sh > /dev/null
a=018f3c1e-7a00-7000-8000-0000000000aa
b=018f3c1e-7a00-7000-8000-0000000000bb
schema_a=tenant_${a//-/}
schema_b=tenant_${b//-/}
for database in payments audit; do
  # As the service itself, so it owns what it makes.
  docker exec -i "$server" psql -X -q -v ON_ERROR_STOP=1 -U "$superuser" -d "$database" << SQL
SET ROLE $database;
CREATE SCHEMA shared;
CREATE TABLE shared.tenant_registry (tenant_id uuid PRIMARY KEY, schema_name text NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'active', status_version integer NOT NULL DEFAULT 0);
CREATE TABLE shared.outbox (id int PRIMARY KEY, payload jsonb NOT NULL);
-- Both refer to the registry, one before it in the alphabet and one after it; the last refers to the first.
CREATE TABLE shared.links (id int PRIMARY KEY, tenant_id uuid NOT NULL REFERENCES shared.tenant_registry);
CREATE TABLE shared.visits (id int PRIMARY KEY, tenant_id uuid NOT NULL REFERENCES shared.tenant_registry, link_id int NOT NULL REFERENCES shared.links);
INSERT INTO shared.tenant_registry VALUES ('$a', '$schema_a'), ('$b', '$schema_b');
INSERT INTO shared.links VALUES (1, '$a'), (2, '$b');
INSERT INTO shared.visits VALUES (1, '$a', 1), (2, '$b', 2);
CREATE SCHEMA $schema_a;
CREATE TABLE $schema_a.entries (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, note text NOT NULL);
INSERT INTO $schema_a.entries (note) SELECT 'a' || n FROM generate_series(1, 1000) n;
CREATE SCHEMA $schema_b;
CREATE TABLE $schema_b.entries (LIKE $schema_a.entries INCLUDING ALL);
INSERT INTO $schema_b.entries (note) VALUES ('b1');
SQL
done
docker exec -i "$server" psql -X -q -v ON_ERROR_STOP=1 -U "$superuser" -d tenants << SQL
SET ROLE tenants;
CREATE SCHEMA shared;
CREATE TABLE shared.tenants (id uuid PRIMARY KEY, status text NOT NULL, status_version integer NOT NULL DEFAULT 0);
CREATE TABLE shared.memberships (tenant_id uuid REFERENCES shared.tenants, user_id text, PRIMARY KEY (tenant_id, user_id));
ALTER TABLE shared.memberships ENABLE ROW LEVEL SECURITY;
ALTER TABLE shared.memberships FORCE ROW LEVEL SECURITY;
RESET ROLE;
INSERT INTO shared.tenants VALUES ('$a', 'active'), ('$b', 'active');
INSERT INTO shared.memberships VALUES ('$a', 'ana'), ('$a', 'both'), ('$b', 'both');
SQL

say "1. backup"
docker run --rm --user 70:70 -v "$work/backup:/backup" "$image" sh -c '
  for day in 1 2 3 4 5 6 7 8; do echo old | gzip > "/backup/chance-2026010${day}T023000Z.sql.gz"; done
  echo half > /backup/chance-20260109T023000Z.sql.gz.part'
client "$work/secrets" backup.sh
dumps > "$work/first"
same "dumps kept" "$(wc -l < "$work/first")" 7
if grep -v '\.sql\.gz$' "$work/first"; then die "something that is no complete dump stayed"; fi
grep -q 'chance-20260108T' "$work/first" || die "the newest of the old dumps is gone"
if grep 'chance-20260102T' "$work/first"; then die "an old dump stayed in place of a newer one"; fi
dump=$(tail -n 1 "$work/first")
refused "a backup with a wrong password" "password authentication failed" "$work/wrong" backup.sh
query "$server" postgres "ALTER DATABASE markets ALLOW_CONNECTIONS false"
refused "a backup while a database lets nobody in" "the dump has no database markets" "$work/secrets" backup.sh
query "$server" postgres "ALTER DATABASE markets ALLOW_CONNECTIONS true"
dumps | grep -v '\.part$' | diff "$work/first" - || die "the failing backup changed the good ones"
echo "after a failing backup the seven are still there"

say "2. one database into restore_check"
refused "a database that no service has" "no database of a service" "$work/secrets" restore-database.sh "/backup/$dump" postgres
client "$work/secrets" restore-database.sh "/backup/$dump" payments
same "restored rows" "$(query "$server" restore_check "SELECT count(*), min(note), max(id) FROM $schema_a.entries")" "1000|a1|1000"
same "restored owner" "$(query "$server" restore_check "SELECT DISTINCT tableowner FROM pg_tables WHERE schemaname IN ('shared', '$schema_a')")" payments
refused "a second restore over the first" "exists already" "$work/secrets" restore-database.sh "/backup/$dump" audit

# A dump without the database, and one that breaks off in it, are both refused, and nothing takes the live one's place.
docker run --rm --user 70:70 -v "$work/backup:/backup" "$image" sh -c "
  gunzip -c '/backup/$dump' | sed 's/^.connect audit\$/\\\\connect another/' | gzip > /backup/without-audit.sql.gz
  gunzip -c '/backup/$dump' | awk '{ print } /^.connect audit\$/ { inside = 1 } inside && /^COPY/ { print \"half a row\"; exit }' | gzip > /backup/half.sql.gz"
query "$server" postgres "DROP DATABASE restore_check"
for kind in without-audit half; do
  refused "a dump: $kind" "audit could not be read" "$work/secrets" restore-database.sh "/backup/$kind.sql.gz" audit
  refused "an exchange after it" "holds nothing, not audit" "$work/secrets" replace-database.sh audit
  query "$server" postgres "DROP DATABASE restore_check"
done
docker run --rm --user 70:70 -v "$work/backup:/backup" "$image" rm /backup/without-audit.sql.gz /backup/half.sql.gz
client "$work/secrets" restore-database.sh "/backup/$dump" payments

say "2b. the restored database in the place of the live one"
# The service: one session that stays, in the middle of a transaction, and a new one every tenth of a second. The Secret's
# password, as its pool would.
key=$(awk '$1 == "payments" { print $4 }' "$work/setup/roles.conf")
service() { docker exec -e "PGPASSWORD=$(< "$work/secrets/$key")" "$server" psql -X -At -h 127.0.0.1 -U payments -d payments -c "$1"; }
query "$server" payments "INSERT INTO $schema_a.entries (note) VALUES ('after the backup')"
refused "another database than the restored one" "holds payments, not audit" "$work/secrets" replace-database.sh audit
# Ended at the worst moment, with both databases closed: by a signal (Ctrl-C, a lost connection), or by a rename that fails.
mkdir "$work/stubs"
for signal in INT HUP TERM none; do
  cat > "$work/stubs/psql" << STUB
#!/bin/sh
case "\$*" in *RENAME*) [ $signal = none ] || kill -$signal "\$PPID"; exit 1 ;; esac
exec /usr/local/bin/psql "\$@"
STUB
  chmod 0755 "$work/stubs/psql"
  if STUBS=$work/stubs client "$work/secrets" replace-database.sh payments > "$work/ended" 2>&1; then die "a replacement that $signal ended counts as done"; fi
  same "both databases after $signal" \
    "$(query "$server" postgres "SELECT string_agg(datname || ' ' || datallowconn, ', ' ORDER BY datname) FROM pg_database WHERE datname ~ '^(payments|restore_check)'")" \
    "payments true, restore_check true"
done
service "BEGIN; SELECT 1; SELECT pg_sleep(120)" > "$work/session" 2>&1 &
session=$!
for _ in $(seq 100); do
  service "SELECT count(*) FROM $schema_a.entries" || true
  sleep 0.1
done > "$work/asked" 2>&1 &
asking=$!
sleep 2
client "$work/secrets" replace-database.sh payments
wait "$session" || true
grep -q "terminating connection" "$work/session" || die "the open session was not ended: $(cat "$work/session")"
wait "$asking"
same "what the service reads before and after, errors left out" "$(grep -E '^[0-9]+$' "$work/asked" | uniq | tr '\n' ' ')" "1001 1000 "
same "sessions turned away, apart from the ones that were ended" \
  "$(grep -vE '^[0-9]+$|not currently accepting connections|terminating connection|server closed the connection|This probably means|before or while processing|connection to server was lost|^$' "$work/asked" || true)" ""
same "the owner and the rights" "$(query "$server" postgres "SELECT pg_get_userbyid(datdba), has_database_privilege('audit', oid, 'CONNECT'), shobj_description(oid, 'pg_database') IS NULL FROM pg_database WHERE datname = 'payments'")" "payments|f|t"
same "the one before is still there, closed" "$(query "$server" postgres "SELECT datallowconn FROM pg_database WHERE datname = 'payments_old'")" f
refused "a second time" "holds nothing, not payments" "$work/secrets" replace-database.sh payments
client "$work/secrets" restore-database.sh "/backup/$dump" payments
refused "while the one before is still there" "payments_old exists already" "$work/secrets" replace-database.sh payments
refused "a way back while something is restored" "restore_check exists already" "$work/secrets" replace-database.sh payments back
query "$server" postgres "DROP DATABASE restore_check"
client "$work/secrets" replace-database.sh payments back
same "what the service reads after the way back" "$(service "SELECT count(*) FROM $schema_a.entries")" 1001
refused "a second way back" "no payments_old to go back to" "$work/secrets" replace-database.sh payments back
client "$work/secrets" replace-database.sh payments
same "and with the restored one again" "$(service "SELECT count(*) FROM $schema_a.entries")" 1000
query "$server" postgres "DROP DATABASE payments_old"
client "$work/secrets" restore-database.sh "/backup/$dump" payments

say "3. one tenant back into the live database"
query "$server" payments "DELETE FROM shared.visits WHERE tenant_id = '$a'; DELETE FROM $schema_a.entries WHERE id > 10; INSERT INTO $schema_b.entries (note) VALUES ('b2, after the backup')"
# Suspended after the backup, as the README asks for before a restore.
query "$server" payments "UPDATE shared.tenant_registry SET status = 'suspended', status_version = 1 WHERE tenant_id = '$a'"
refused "a tenant into another service's database" "holds payments, not audit" "$work/secrets" tenant.sh restore "$a" audit
refused "a tenant the backup does not know" "does not know the tenant" "$work/secrets" tenant.sh restore 018f3c1e-7a00-7000-8000-0000000000cc payments
refused "an id that is none" "usage" "$work/secrets" tenant.sh restore "$a'; --" payments
# One question after the other goes wrong, as when the name of the server cannot be looked up for a moment.
for number in $(seq 30); do
  cat > "$work/stubs/psql" << STUB
#!/bin/sh
n=1
until mkdir "/tmp/question-\$n" 2> /dev/null; do n=\$((n + 1)); done
[ "\$n" -ne $number ] || { echo "could not translate host name" >&2; exit 2; }
exec /usr/local/bin/psql "\$@"
STUB
  if STUBS=$work/stubs client "$work/secrets" tenant.sh restore "$a" payments > "$work/ended" 2>&1; then
    if grep "could not translate" "$work/ended"; then die "a restore whose question $number failed counts as done"; fi
    break
  fi
  same "the tenant after question $number failed" "$(query "$server" payments "SELECT count(*) FROM $schema_a.entries")" 10
done
[[ $number -gt 5 && $number -lt 30 ]] || die "expected some questions, each of which ends the restore, got $number"
echo "refused: a restore of which any one of $((number - 1)) questions fails"
same "the tenant's rows" "$(query "$server" payments "SELECT count(*) FROM $schema_a.entries")" 1000
same "the next id" "$(query "$server" payments "SET ROLE payments; INSERT INTO $schema_a.entries (note) VALUES ('goes on') RETURNING id")" 1001
same "the other tenant's rows" "$(query "$server" payments "SELECT string_agg(note, '; ' ORDER BY id) FROM $schema_b.entries")" "b1; b2, after the backup"
same "the registry" "$(query "$server" payments "SELECT string_agg(status || ' ' || status_version, ', ' ORDER BY tenant_id) FROM shared.tenant_registry")" "suspended 1, active 0"
same "tables that refer to each other" "$(query "$server" payments "SELECT string_agg(id || ' ' || link_id, ', ' ORDER BY id) FROM shared.visits")" "1 1, 2 2"
# A copy that can be read only in part: the file of a table is gone.
query "$server" restore_check "CHECKPOINT"
docker exec "$server" sh -c "rm \"\$PGDATA/$(query "$server" restore_check "SELECT pg_relation_filepath('$schema_a.entries')")\""
refused "a tenant whose rows cannot be read" "nothing was changed in payments" "$work/secrets" tenant.sh restore "$a" payments
same "the tenant's rows afterwards" "$(query "$server" payments "SELECT count(*) FROM $schema_a.entries")" 1001
query "$server" postgres "DROP DATABASE restore_check"

say "3b. rows of shared tables, and nothing at all when a part cannot be read"
client "$work/secrets" restore-database.sh "/backup/$dump" tenants
query "$server" tenants "DELETE FROM shared.memberships WHERE tenant_id = '$a'; INSERT INTO shared.memberships VALUES ('$b', 'new')"
client "$work/secrets" tenant.sh restore "$a" tenants
same "memberships" "$(query "$server" tenants "SELECT string_agg(user_id, ' ' ORDER BY tenant_id, user_id) FROM shared.memberships")" "ana both both new"
query "$server" restore_check "ALTER TABLE shared.memberships ADD COLUMN later text"
refused "a backup with another table layout" "nothing was changed in tenants" "$work/secrets" tenant.sh restore "$a" tenants
same "memberships afterwards" "$(query "$server" tenants "SELECT count(*) FROM shared.memberships")" 4
query "$server" postgres "DROP DATABASE restore_check"

say "4. remove one tenant everywhere"
refused "an active tenant" "only a suspended one" "$work/secrets" tenant.sh remove "$a"
# Suspended, active again and suspended: payments has read all of it, audit nothing and then only the first.
query "$server" tenants "UPDATE shared.tenants SET status = 'suspended', status_version = 3 WHERE id = '$a'"
query "$server" payments "UPDATE shared.tenant_registry SET status_version = 3 WHERE tenant_id = '$a'"
refused "a tenant that a service still holds for active" "in audit the tenant $a is still active" "$work/secrets" tenant.sh remove "$a"
query "$server" audit "UPDATE shared.tenant_registry SET status = 'suspended', status_version = 1 WHERE tenant_id = '$a'"
refused "a tenant whose last suspension a service has not read" "in audit the tenant $a is still suspended at change 1 of 3" "$work/secrets" tenant.sh remove "$a"
query "$server" audit "UPDATE shared.tenant_registry SET status_version = 3 WHERE tenant_id = '$a'"
# Somebody holds a table: the database is changed as a whole or not at all.
docker exec "$server" psql -X -q -U "$superuser" -d payments -c "BEGIN; LOCK TABLE shared.links IN SHARE MODE; SELECT pg_sleep(16)" > /dev/null &
holder=$!
sleep 1
refused "a removal while a table is held" "payments was not changed" "$work/secrets" tenant.sh remove "$a"
same "the schema after it" "$(query "$server" payments "SELECT count(*) > 0 FROM $schema_a.entries")" t
wait "$holder"
# The second run finishes the first; the record is what both have printed.
mv "$work/refused" "$work/removed"
client "$work/secrets" tenant.sh remove "$a" | tee -a "$work/removed"
grep -q '^payments: 1 tables of its schema dropped$' "$work/removed" || die "the record misses the schema of payments"
grep -q '^tenants: 2 rows of memberships deleted$' "$work/removed" || die "the record misses the memberships"
for database in payments audit; do
  same "$database, schemas left" "$(query "$server" "$database" "SELECT string_agg(nspname, ' ') FROM pg_namespace WHERE nspname LIKE 'tenant\_%'")" "$schema_b"
  same "$database, links and visits left" "$(query "$server" "$database" "SELECT (SELECT string_agg(id::text, ' ') FROM shared.links) || ' ' || (SELECT string_agg(id::text, ' ') FROM shared.visits)")" "2 2"
  same "$database, registry left" "$(query "$server" "$database" "SELECT string_agg(tenant_id::text, ' ') FROM shared.tenant_registry")" "$b"
done
same "the other tenant's rows" "$(query "$server" payments "SELECT count(*) FROM $schema_b.entries")" 2
same "memberships left" "$(query "$server" tenants "SELECT string_agg(user_id, ' ' ORDER BY user_id) FROM shared.memberships")" "both new"
same "the tenant's own row stays as the record" "$(query "$server" tenants "SELECT status FROM shared.tenants WHERE id = '$a'")" suspended
client "$work/secrets" tenant.sh remove "$a" > "$work/again"
grep -q '^audit: does not know the tenant$' "$work/again" || die "the second run does not say that audit no longer knows the tenant"
echo "a second run is harmless"

say "5. the whole dump into an empty server"
start "$server-empty"
# The one role an empty server has already.
docker run --rm --user 70:70 -v "$work/backup:/backup:ro" "$image" gunzip -c "/backup/$dump" | grep -v "^CREATE ROLE $superuser;\$" \
  | docker exec -i "$server-empty" psql -X -q -v ON_ERROR_STOP=1 -U "$superuser" -d postgres > /dev/null
same "databases" "$(query "$server-empty" postgres "SELECT count(*) FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres'")" 7
same "rows of tenant A in payments" "$(query "$server-empty" payments "SELECT count(*) FROM $schema_a.entries")" 1000
same "who may connect to payments" "$(query "$server-empty" payments "SELECT has_database_privilege('audit', 'payments', 'CONNECT')")" f

say "5b. every database into a server whose setup Job has run, with the services at its door"
start "$server-new"
ON=$server-new client "$work/secrets" setup-databases.sh > /dev/null
docker exec "$server-new" psql -X -q -U "$superuser" -d payments -c "SET ROLE payments; CREATE SCHEMA shared; CREATE TABLE shared.made_by_a_migration ()"
for database in $(awk '$3 == "owner" { print $2 }' "$work/setup/roles.conf"); do
  ON=$server-new client "$work/secrets" restore-database.sh "/backup/$dump" "$database" > /dev/null
  ON=$server-new client "$work/secrets" replace-database.sh "$database"
done
same "rows of tenant A in payments" "$(query "$server-new" payments "SELECT count(*) FROM $schema_a.entries")" 1000
same "nothing of the empty one" "$(query "$server-new" payments "SELECT count(*) FROM pg_tables WHERE tablename = 'made_by_a_migration'")" 0
ON=$server-new client "$work/secrets" check-access.sh | tail -n 1

printf '\nall checks passed\n'
