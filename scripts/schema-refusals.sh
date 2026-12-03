#!/usr/bin/env bash
# Shows that the chart refuses what it promises to refuse (values.schema.json) and accepts what the organization's
# workflow passes. Each case renders the chart with the prod values and one change. Needs helm.
# Usage: scripts/schema-refusals.sh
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
refuses "an unknown top-level key (a typo)" --set 'persistance.size=4Gi'
refuses "a password in the values (superuser.password)" --set-string 'superuser.password=example-not-a-secret'
refuses "a password where a key name goes" --set-string 'superuser.passwordKey=hunter2'
refuses "another Service name" --set 'serviceName=db'
refuses "another port" --set 'port=5433'
refuses "an image without a digest" --set-string 'image.digest='
refuses "another major version" --set-string 'image.tag=17.6-alpine'
refuses "a CPU limit" --set-string 'resources.limits.cpu=500m'

if [[ "$failed" -ne 0 ]]; then
  echo "schema refusals FAILED"
  exit 1
fi
echo "schema refusals passed"
