#!/bin/sh
# Puts restore_check, which restore-database.sh has filled, in the place of the service's live database. The live one stays
# beside it as <database>_old, until somebody drops it.
#   replace-database.sh payments
# The Pods of the service may run on: Argo CD would bring them back anyway. Nobody can connect to either database while the
# names change, about a second; then the pools of the service connect to the new one by themselves.
# Environment: that of lib.sh.
# shellcheck source=helm/files/lib.sh
. "$(dirname "$0")/lib.sh"
export PGAPPNAME=database-restore
database=${1:?the database}
old=${database}_old

service_databases | grep -qx "$database" || die "$database is no database of a service"
holds=$(sql -At -c "SELECT shobj_description(oid, 'pg_database') FROM pg_database WHERE datname = '$scratch'")
[ "$holds" = "$database" ] || die "$scratch holds ${holds:-nothing}, not $database: run restore-database.sh first"
[ -z "$(sql -At -c "SELECT 1 FROM pg_database WHERE datname = '$old'")" ] || die "$old exists already: look at it, then drop it"

close() {
  sql -c "ALTER DATABASE $1 ALLOW_CONNECTIONS false"
  # Waits up to ten seconds for each session to be gone.
  sql -At -c "SELECT pg_terminate_backend(pid, 10000) FROM pg_stat_activity WHERE datname = '$1'" > /dev/null
}
# Whatever goes wrong from here on, the service gets its database back.
open() {
  for name in $(sql -At -c "SELECT datname FROM pg_database WHERE datname IN ('$database', '$scratch')"); do
    sql -c "ALTER DATABASE $name ALLOW_CONNECTIONS true"
  done
}
trap open EXIT
close "$database"
close "$scratch"
sql --single-transaction -c "ALTER DATABASE $database RENAME TO $old" -c "ALTER DATABASE $scratch RENAME TO $database" \
  -c "COMMENT ON DATABASE $database IS NULL" > /dev/null || die "nothing was changed: $database is the one from before"
# The owner and the rights, before anybody is let in.
sh "$(dirname "$0")/setup-databases.sh" > /dev/null

echo "$database is the restored one now, the one before it is $old"
