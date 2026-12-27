#!/usr/bin/env bash
# Shows that a client whose node is gone does not keep its locks: nobody closes its connection, so only the server's own
# TCP settings (values.yaml, config.tcp_*) end it. A throwaway PostgreSQL with the chart's image and arguments, and three
# clients that each hold a lock in an open transaction:
#   quiet      cut from the network while the server waits for its next statement (found by the keepalives);
#   answered   cut while the server works on its statement, so the answer is never acknowledged (tcp_user_timeout);
#   alive      as quiet as the first, but still there: it must keep its lock.
# A fourth, slow, reads rows through helm/files/lib.sh as the maintenance scripts do, and stops reading for longer than
# tcp_user_timeout, like a restore whose other end is busy. It must get every row.
#
# Needs docker, helm and python3 with PyYAML. LIMIT (default 90) is how many seconds a lost lock may last.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
server=${NAME:-database-lost-client-test}
limit=${LIMIT:-90}
work=$(mktemp -d)

finish() {
  docker rm -f "$server" "$server-quiet" "$server-answered" "$server-alive" "$server-slow" > /dev/null 2>&1 || true
  docker network rm "$server" > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap finish EXIT

die() {
  echo "FAIL: $*" >&2
  exit 1
}

helm template database "$root/helm" --namespace prod -f "$root/helm/values-prod.yaml" > "$work/render.yaml"
python3 "$root/scripts/extract_render.py" "$work/render.yaml" "$work"
image=$(< "$work/image")
mapfile -t server_args < "$work/server-args"
printf '%s\n' "${server_args[@]}" | grep '^tcp_' || echo "no TCP settings: the system's own apply"

password=$(head -c 30 /dev/urandom | base64 | tr -d '/+=\n')
printf 'POSTGRES_USER=postgres\nPOSTGRES_PASSWORD=%s\n' "$password" > "$work/server.env"
printf 'PGHOST=%s\nPGUSER=postgres\nPGPASSWORD=%s\n' "$server" "$password" > "$work/client.env"
mkdir "$work/secrets"
printf '%s' "$password" > "$work/secrets/POSTGRES_PASSWORD"

docker network create "$server" > /dev/null
docker run -d --name "$server" --network "$server" --env-file "$work/server.env" "$image" "${server_args[@]}" > /dev/null
for _ in $(seq 90); do
  docker exec "$server" pg_isready -q -h 127.0.0.1 && break
  sleep 1
done

# A client that takes the advisory lock $2 and stays in its transaction; $3 is what it asks next.
hold() {
  docker run -d --name "$server-$1" --network "$server" --env-file "$work/client.env" -e SQL="BEGIN; SELECT pg_advisory_xact_lock($2); ${3:-}" \
    "$image" sh -c '(echo "$SQL"; sleep 600) | psql -X -q' > /dev/null
}
locks() { docker exec "$server" psql -X -At -U postgres -c "SELECT coalesce(string_agg(objid::text, ' ' ORDER BY objid), '') FROM pg_locks WHERE locktype = 'advisory' AND granted"; }

hold quiet 1
hold answered 2 'SELECT pg_sleep(8);'
hold alive 3
# 30 MB, more than the buffers on the way take.
docker run -d --name "$server-slow" --network "$server" -e PGHOST="$server" -e SUPERUSER=postgres -e SUPERUSER_PASSWORD_KEY=POSTGRES_PASSWORD \
  -v "$work/setup:/etc/postgres-setup:ro" -v "$work/secrets:/run/secrets/database:ro" "$image" sh -c \
  '. /etc/postgres-setup/lib.sh; sql -c "COPY (SELECT repeat(chr(120), 100) FROM generate_series(1, 300000)) TO stdout" | (sleep 75; wc -l)' > /dev/null
for _ in $(seq 20); do
  held=$(locks)
  [[ "$held" == "1 2 3" ]] && break
  sleep 0.3
done
[[ "$held" == "1 2 3" ]] || die "the clients hold the locks '$held' instead of 1 2 3"

for name in quiet answered; do docker network disconnect -f "$server" "$server-$name"; done
start=$SECONDS
echo "two clients cut from the network"
quiet='' answered=''
while [[ -z "$quiet" || -z "$answered" ]]; do
  after=$((SECONDS - start))
  held=" $(locks) "
  if [[ -z "$quiet" && "$held" != *" 1 "* ]]; then quiet=$after; echo "after $after s: the lock of the quiet client is free"; fi
  if [[ -z "$answered" && "$held" != *" 2 "* ]]; then answered=$after; echo "after $after s: the lock of the client with an answer on its way is free"; fi
  [[ "$held" == *" 3 "* ]] || die "the client that is still there lost its lock after $after s"
  if ((after > limit)); then die "after $after s these locks are still held:${held}(3 is the living client's)"; fi
  sleep 1
done
echo "the client that is still there keeps its lock"

docker wait "$server-slow" > /dev/null
rows=$(docker logs "$server-slow" 2>&1 | tail -n 1 | tr -d ' ')
[[ "$rows" == 300000 ]] || die "the client that stopped reading for 75 s did not get all rows: $(docker logs "$server-slow" 2>&1 | tail -n 3)"
echo "the client that stopped reading for 75 s got all $rows rows"
