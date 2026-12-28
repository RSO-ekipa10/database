#!/usr/bin/env bash
# Runs the chart's setup script and access test against a throwaway PostgreSQL in Docker, as the cluster would run
# them: the image, the server's arguments and environment and the preStop command come from the rendered StatefulSet,
# the scripts and roles.conf from the rendered ConfigMap (prod values plus scripts/test-values.yaml, which adds an
# extra role). Server and clients run as user 70 on a read-only root file system, writable only where the chart
# mounts something. It checks that
#   1. a second setup run creates nothing and leaves the same roles, limits, owners and rights;
#   2. every role reaches its own database and is refused on all the others;
#   3. a rotated password is refused until the next setup run, works after it, and the old one stops working;
#   4. the server stops cleanly on the chart's fast stop and starts again on its data.
# The passwords are random, live in a temporary directory and are gone at the end.
#
# Needs docker, helm and python3 with PyYAML. CPUS (default 0.5) caps each container.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
server=${NAME:-database-setup-test}
volume="$server-data"
cpus=${CPUS:-0.5}
work=$(mktemp -d)

finish() {
  docker rm -f "$server" "$server-client" > /dev/null 2>&1 || true
  docker volume rm -f "$volume" > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap finish EXIT
# User 70 in the containers reads what is mounted from here.
chmod 0755 "$work"

say() { printf '\n--- %s\n' "$*"; }
die() {
  echo "FAIL: $*" >&2
  exit 1
}
new_password() { head -c 30 /dev/urandom | base64 | tr -d '/+=\n'; }

say "render the chart and take out what the Pods run"
helm template database "$root/helm" --namespace prod -f "$root/helm/values-prod.yaml" -f "$root/scripts/test-values.yaml" > "$work/render.yaml"
python3 "$root/scripts/extract_render.py" "$work/render.yaml" "$work"
image=$(< "$work/image")
mapfile -t server_args < "$work/server-args"
mapfile -t prestop < "$work/prestop"
conf="$work/setup/roles.conf"
superuser=$(sed -n 's/^POSTGRES_USER=//p' "$work/server.env")
superuser_file=$(sed -n 's/^POSTGRES_PASSWORD_FILE=//p' "$work/server.env")
grep -v '^#' "$conf"

say "random passwords for the superuser and every role"
mkdir -m 0755 "$work/secrets"
for key in "$(basename "$superuser_file")" $(awk '!/^#/ && NF { print $4 }' "$conf"); do
  new_password > "$work/secrets/$key"
done
chmod 0444 "$work/secrets"/*
ls "$work/secrets"

say "start the server as the chart does"
docker run -d --name "$server" --cpus "$cpus" --user 70:70 --read-only \
  --tmpfs /var/run/postgresql:uid=70,gid=70,mode=0775 --tmpfs /tmp:uid=70,gid=70,mode=1777 \
  -v "$volume:/var/lib/postgresql" -v "$work/secrets:$(dirname "$superuser_file"):ro" \
  --env-file "$work/server.env" "$image" "${server_args[@]}" > /dev/null
wait_ready() {
  for _ in $(seq 90); do
    docker exec "$server" pg_isready -q -h 127.0.0.1 && return 0
    sleep 1
  done
  docker logs --tail 30 "$server"
  die "the server did not get ready"
}
wait_ready
docker exec "$server" psql -X -At -U "$superuser" -d postgres -c 'SELECT version()'

# One of the ConfigMap's scripts in a second container on the server's network, with the Job's environment.
client() {
  docker run --rm --name "$server-client" --cpus "$cpus" --user 70:70 --read-only --tmpfs /tmp:uid=70,gid=70,mode=1777 \
    --network "container:$server" -v "$work/setup:/etc/postgres-setup:ro" -v "$2:/run/secrets/database:ro" \
    --env-file "$work/client.env" -e PGHOST=127.0.0.1 "$image" sh "/etc/postgres-setup/$1"
}
# Every login role with its limit and attributes, every database with its owner and rights.
inventory() {
  docker exec "$server" psql -X -At -U "$superuser" -d postgres -c "
    SELECT format('role %s limit %s super %s createdb %s createrole %s', rolname, rolconnlimit, rolsuper, rolcreatedb, rolcreaterole)
      FROM pg_roles WHERE rolcanlogin AND rolname <> current_user
    UNION ALL
    SELECT format('database %s owner %s rights %s', datname, pg_get_userbyid(datdba), coalesce(datacl::text, 'default'))
      FROM pg_database
    ORDER BY 1"
}

say "setup, first run"
client setup-databases.sh "$work/secrets"
inventory | tee "$work/inventory-1"

say "setup, second run: nothing may be created or change"
client setup-databases.sh "$work/secrets" > "$work/run-2"
if grep 'created' "$work/run-2"; then die "the second run created something"; fi
inventory > "$work/inventory-2"
diff "$work/inventory-1" "$work/inventory-2" || die "the second run changed roles or databases"
echo "nothing created, nothing changed"

say "access test"
client check-access.sh "$work/secrets"

say "a role that somebody gave more, until the next setup run takes it back"
docker exec "$server" psql -X -q -U "$superuser" -d postgres -c "ALTER ROLE tenants BYPASSRLS; ALTER ROLE audit CONNECTION LIMIT -1"
if client check-access.sh "$work/secrets" > "$work/more" 2>&1; then die "the access test passed with a role that sees every tenant's rows"; fi
grep -E '^FAIL' "$work/more"
[[ "$(grep -cE '^FAIL (tenants: more than a plain login|audit: a limit of -1 connections)' "$work/more")" == 2 ]] || die "the access test missed one of the two"
client setup-databases.sh "$work/secrets" > /dev/null
client check-access.sh "$work/secrets" | tail -n 1

read -r role _ _ key _ < <(awk '$3 == "owner" { print; exit }' "$conf")
say "rotate the password of $role ($key)"
cp -a "$work/secrets" "$work/secrets-before"
chmod 0644 "$work/secrets/$key"
new_password > "$work/secrets/$key"
if client check-access.sh "$work/secrets" > "$work/rotated" 2>&1; then die "the new password of $role worked before the setup ran"; fi
grep -q "^FAIL $role: .*password authentication failed" "$work/rotated" || die "the new password failed for another reason: $(grep '^FAIL' "$work/rotated")"
echo "before the setup run: the new password is refused"
client setup-databases.sh "$work/secrets" > /dev/null
client check-access.sh "$work/secrets" | tail -n 1
if client check-access.sh "$work/secrets-before" > "$work/old" 2>&1; then die "the old password of $role still works"; fi
[[ "$(grep -c '^FAIL' "$work/old")" == 1 ]] && grep -q "^FAIL $role: .*password authentication failed" "$work/old" \
  || die "with the old passwords something else failed too: $(grep '^FAIL' "$work/old")"
echo "after it: the new password works, the old one is refused"

say "fast stop and restart on the same data"
# The chart's preStop, then the image's stop signal, which the runtime sends after the hook.
signal=$(docker image inspect --format '{{.Config.StopSignal}}' "$image")
docker exec "$server" "${prestop[@]}"
docker kill --signal "${signal:-SIGTERM}" "$server" > /dev/null 2>&1 || true
code=$(docker wait "$server")
[[ "$code" == 0 ]] || die "the server exited with $code after the fast stop"
echo "stopped with exit code 0 (preStop ${prestop[*]}, then $signal)"
docker start "$server" > /dev/null
wait_ready
client check-access.sh "$work/secrets" | tail -n 1

printf '\nall checks passed\n'
