#!/usr/bin/env bash
# Shows that the chart refuses what it promises to refuse (values.schema.json and database.rolesConf in _helpers.tpl)
# and accepts what the organization's workflow passes. Each case renders the chart with the prod values and one
# change. Needs helm. Usage: scripts/schema-refusals.sh
set -uo pipefail

chart="$(cd "$(dirname "$0")/.." && pwd)/helm"
failed=0

render() { helm template database "$chart" --namespace prod -f "$chart/values-prod.yaml" "$@" > /dev/null 2>&1; }

refuses() {
  local why=$1
  shift
  if render "$@"; then
    echo "FAIL accepted: $why"
    failed=1
  else
    echo "ok refused: $why"
  fi
}

accepts() {
  local why=$1
  shift
  if render "$@"; then
    echo "ok accepted: $why"
  else
    echo "FAIL refused: $why"
    failed=1
  fi
}

accepts "the prod values as they are"
accepts "the workflow's podAnnotations.checksum/app-env" --set-string 'podAnnotations.checksum/app-env=5f2c9a01'
refuses "an unknown top-level key (a typo)" --set 'persistance.size=4Gi'
refuses "a password in the values (superuser.password)" --set-string 'superuser.password=example-not-a-secret'
refuses "a password where a key name goes" --set-string 'superuser.passwordKey=hunter2'
refuses "another Service name" --set 'serviceName=db'
refuses "another port" --set 'port=5433'
refuses "an image without a digest" --set-string 'image.digest='
refuses "another major version" --set-string 'image.tag=17.6-alpine'
refuses "a CPU limit" --set-string 'resources.limits.cpu=500m'
refuses "connection limits that leave no room in max_connections" --set-string 'config.max_connections=60'
refuses "the NetworkPolicy switch as text" --set-string 'networkPolicy.enabled=yes'
refuses "a backup that keeps nothing" --set 'backup.keep=0'
refuses "a backup schedule that is no cron line" --set-string 'backup.schedule=every night'
refuses "an unknown key under backup" --set 'backup.retention=7'
refuses "a CPU limit on the backup" --set-string 'backup.resources.limits.cpu=100m'

# The list of databases: --set on one item would replace the whole list (Helm does not merge lists), so each case
# edits a copy of a complete values file.
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
values="$chart/values.yaml"
test_values="$(dirname "$0")/test-values.yaml"
edited() {
  sed -e "$1" "$2" > "$scratch/edited.yaml"
  echo "$scratch/edited.yaml"
}
refuses "a password on a database entry" -f "$(edited 's/^    role: tenants$/&\n    password: example-not-a-secret/' "$values")"
refuses "a role starting with the reserved pg_" -f "$(edited 's/^    role: audit$/    role: pg_audit/' "$values")"
refuses "a database listed twice" -f "$(edited 's/^  - name: payments$/  - name: tenants/' "$values")"
refuses "a role used by two databases" -f "$(edited 's/^    role: payments$/    role: tenants/' "$values")"
refuses "a role named like the superuser" -f "$(edited 's/^    role: markets$/    role: postgres/' "$values")"
refuses "a Secret key used twice" -f "$(edited 's/AUDIT_DB_PASSWORD/PAYMENTS_DB_PASSWORD/' "$values")"
refuses "an extra role named like its service's role" -f "$(edited 's/^      - name: trading_app$/      - name: trading/' "$test_values")"
refuses "an extra role without a Secret key" -f "$(edited '/TRADING_APP_DB_PASSWORD/d' "$test_values")"
accepts "an extra role with its key and limit (scripts/test-values.yaml)" -f "$test_values"

# scripts/test-values.yaml repeats the list; it must not drift from values.yaml apart from its extra role.
owner_fields() { grep -E '^  - name:|^    (role|passwordKey|app|connectionLimit):' "$1"; }
if diff <(owner_fields "$values") <(owner_fields "$test_values") > /dev/null; then
  echo "ok: scripts/test-values.yaml lists the databases of values.yaml"
else
  echo "FAIL scripts/test-values.yaml lists other databases than values.yaml"
  failed=1
fi

if [[ "$failed" -ne 0 ]]; then
  echo "schema refusals FAILED"
  exit 1
fi
echo "schema refusals passed"
