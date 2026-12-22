#!/usr/bin/env bash
# Runs the chart's backup script against a throwaway PostgreSQL in Docker, with the image, the
# scripts and the environment of the rendered chart, as user 70 on a read-only root file system. It checks that
#   1. a backup leaves the newest seven complete dumps, and a failing one leaves the old ones alone;
#   2. the whole dump restores into an empty server.
# The tables stand in for the services': a registry of tenants and a schema per tenant.
#
# Needs docker, helm and python3 with PyYAML. CPUS (default 1) caps each container.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
server=${NAME:-database-backup-test}
cpus=${CPUS:-1}
work=$(mktemp -d)

finish() {
  docker rm -f "$server" "$server-empty" > /dev/null 2>&1 || true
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
    -v "$work/secrets:$(dirname "$superuser_file"):ro" --env-file "$work/server.env" "$image" > /dev/null
  for _ in $(seq 90); do
    docker exec "$1" pg_isready -q -h 127.0.0.1 && return 0
    sleep 1
  done
  docker logs --tail 30 "$1"
  die "$1 did not get ready"
}
# A script of the ConfigMap as the backup's Pod would run it: client <secrets> <script> <argument>...
client() {
  local secrets=$1 script=$2
  shift 2
  docker run --rm --cpus "$cpus" --user 70:70 --read-only --tmpfs /tmp:uid=70,gid=70,mode=1777 \
    --network "container:$server" -v "$work/setup:/etc/postgres-setup:ro" -v "$secrets:/run/secrets/database:ro" -v "$work/backup:/backup" \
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
CREATE TABLE shared.tenant_registry (tenant_id uuid PRIMARY KEY, schema_name text NOT NULL UNIQUE);
CREATE TABLE shared.outbox (id int PRIMARY KEY, payload jsonb NOT NULL);
INSERT INTO shared.tenant_registry VALUES ('$a', '$schema_a'), ('$b', '$schema_b');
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
CREATE TABLE shared.tenants (id uuid PRIMARY KEY, status text NOT NULL);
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
dumps | grep -v '\.part$' | diff "$work/first" - || die "the failing backup changed the good ones"
echo "after a failing backup the seven are still there"

say "2. the whole dump into an empty server"
start "$server-empty"
# The one role an empty server has already.
docker run --rm --user 70:70 -v "$work/backup:/backup:ro" "$image" gunzip -c "/backup/$dump" | grep -v "^CREATE ROLE $superuser;\$" \
  | docker exec -i "$server-empty" psql -X -q -v ON_ERROR_STOP=1 -U "$superuser" -d postgres > /dev/null
same "databases" "$(query "$server-empty" postgres "SELECT count(*) FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres'")" 7
same "rows of tenant A in payments" "$(query "$server-empty" payments "SELECT count(*) FROM $schema_a.entries")" 1000
same "who may connect to payments" "$(query "$server-empty" payments "SELECT has_database_privilege('audit', 'payments', 'CONNECT')")" f

printf '\nall checks passed\n'
