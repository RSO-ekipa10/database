# shellcheck shell=sh
# Sourced by backup.sh, restore-database.sh, replace-database.sh and tenant.sh: a login as the superuser with the password from the
# Secret's file (never an argument, never printed), and a psql that stops at the first error.
#
# Environment: PGHOST, PGPORT, SUPERUSER, SUPERUSER_PASSWORD_KEY; ROLES_CONF and SECRETS_DIR when not the defaults.
set -eu
# shellcheck disable=SC3040 # busybox ash, the image's sh, has it
set -o pipefail

roles_conf=${ROLES_CONF:-/etc/postgres-setup/roles.conf}
secrets_dir=${SECRETS_DIR:-/run/secrets/database}
: "${PGHOST:?}" "${SUPERUSER:?}" "${SUPERUSER_PASSWORD_KEY:?}"
export PGUSER="$SUPERUSER" PGDATABASE=postgres PGCONNECT_TIMEOUT=5
# tcp_user_timeout also ends a connection whose client does not read for that long. A dump waits here while the other end
# of its pipe is busy with a large statement. temp_file_limit would end the build of a large index.
export PGOPTIONS="-c tcp_user_timeout=0 -c temp_file_limit=-1"

die() {
  echo "$*" >&2
  exit 1
}

[ -s "$secrets_dir/$SUPERUSER_PASSWORD_KEY" ] || die "the Secret has no value for $SUPERUSER_PASSWORD_KEY: add it to DATABASE_ENV"
PGPASSWORD=$(cat "$secrets_dir/$SUPERUSER_PASSWORD_KEY")
export PGPASSWORD

sql() {
  psql -X -q -w -v ON_ERROR_STOP=1 "$@"
}

# The databases of the services, one per line.
service_databases() {
  awk '$3 == "owner" { print $2 }' "$roles_conf"
}
# Not a pipe into "grep -q": it leaves at its match, and pipefail then counts the writer it cut off.
is_service_database() {
  [ -n "$(awk -v name="$1" '$3 == "owner" && $2 == name' "$roles_conf")" ]
}

# Where restore-database.sh puts a database of a dump, and tenant.sh takes a tenant from.
# shellcheck disable=SC2034 # used by the scripts that source this
scratch=restore_check
