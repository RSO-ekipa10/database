# shellcheck shell=sh
# Sourced by backup.sh: a login as the superuser with the password from the
# Secret's file (never an argument, never printed), and a psql that stops at the first error.
#
# Environment: PGHOST, PGPORT, SUPERUSER, SUPERUSER_PASSWORD_KEY; SECRETS_DIR when not the default.
set -eu
# shellcheck disable=SC3040 # busybox ash, the image's sh, has it
set -o pipefail

secrets_dir=${SECRETS_DIR:-/run/secrets/database}
: "${PGHOST:?}" "${SUPERUSER:?}" "${SUPERUSER_PASSWORD_KEY:?}"
export PGUSER="$SUPERUSER" PGDATABASE=postgres PGCONNECT_TIMEOUT=5

die() {
  echo "$*" >&2
  exit 1
}

[ -s "$secrets_dir/$SUPERUSER_PASSWORD_KEY" ] || die "the Secret has no value for $SUPERUSER_PASSWORD_KEY: add it to DATABASE_ENV"
PGPASSWORD=$(cat "$secrets_dir/$SUPERUSER_PASSWORD_KEY")
export PGPASSWORD
