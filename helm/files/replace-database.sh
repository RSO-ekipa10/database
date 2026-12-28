#!/bin/sh
# Puts restore_check, which restore-database.sh has filled, in the place of the service's live database. The live one stays
# beside it as <database>_old, until somebody drops it.
#   replace-database.sh payments
#   replace-database.sh payments back    the one before takes its place again, and the restored one is restore_check
# The Pods of the service may run on: Argo CD would bring them back anyway. Nobody can connect to either database while the
# names change, about a second; then the pools of the service connect to the new one by themselves.
# Environment: that of lib.sh.
# shellcheck source=helm/files/lib.sh
. "$(dirname "$0")/lib.sh"
export PGAPPNAME=database-restore
database=${1:?the database}
old=${database}_old

exists() { [ -n "$(sql -At -c "SELECT 1 FROM pg_database WHERE datname = '$1'")" ]; }

service_databases | grep -qx "$database" || die "$database is no database of a service"
case ${2:-} in
  '')
    from=$scratch aside=$old comment=NULL
    holds=$(sql -At -c "SELECT shobj_description(oid, 'pg_database') FROM pg_database WHERE datname = '$scratch'")
    [ "$holds" = "$database" ] || die "$scratch holds ${holds:-nothing}, not $database: run restore-database.sh first"
    if exists "$old"; then
      die "$old exists already. It is the live database from before the last replacement, with all that was written until then:" \
        "\"replace-database.sh $database back\" brings it back. Drop it only when nobody needs it any more"
    fi
    ;;
  back)
    from=$old aside=$scratch comment="'$database'"
    exists "$old" || die "there is no $old to go back to"
    if exists "$scratch"; then die "$scratch exists already: drop it first"; fi
    ;;
  *) die "usage: replace-database.sh <database> [back]" ;;
esac

close() {
  sql -c "ALTER DATABASE $1 ALLOW_CONNECTIONS false"
  # Waits up to ten seconds for each session to be gone.
  sql -At -c "SELECT pg_terminate_backend(pid, 10000) FROM pg_stat_activity WHERE datname = '$1'" > /dev/null
}
# The owner, and who may connect: what setup-databases.sh would set.
rights() {
  awk -v name="$from" -v database="$database" '$2 == database {
    if ($3 == "owner") printf "ALTER DATABASE %s OWNER TO \"%s\"; REVOKE ALL ON DATABASE %s FROM PUBLIC;\n", name, $1, name
    if ($3 == "connect") printf "GRANT CONNECT ON DATABASE %s TO \"%s\";\n", name, $1
  }' "$roles_conf"
}

# Ctrl-C and a lost connection too: without a trap of their own they end the shell and skip the one of EXIT.
open() {
  sql -c "ALTER DATABASE $database ALLOW_CONNECTIONS true" || echo "$database may still be closed: run this once more" >&2
  if exists "$scratch"; then sql -c "ALTER DATABASE $scratch ALLOW_CONNECTIONS true"; fi
}
trap open EXIT
trap 'exit 130' INT HUP TERM
close "$database"
close "$from"
# All or nothing, so there is no moment with a new database that its service cannot use.
sql --single-transaction -c "$(rights)" \
  -c "ALTER DATABASE $database RENAME TO $aside" -c "ALTER DATABASE $from RENAME TO $database" \
  -c "COMMENT ON DATABASE $aside IS $comment" -c "COMMENT ON DATABASE $database IS NULL" \
  -c "ALTER DATABASE $database ALLOW_CONNECTIONS true" > /dev/null || die "nothing was changed: $database is the one from before"

echo "$database was replaced, the one before it is $aside now"
