#!/bin/sh
# Puts one database of a dump into the new database restore_check, next to the live ones, which it does not touch.
#   restore-database.sh /backup/chance-<time>.sql.gz payments
# Environment: that of lib.sh.
# shellcheck source=helm/files/lib.sh
. "$(dirname "$0")/lib.sh"
export PGAPPNAME=database-restore
dump=${1:?the dump} database=${2:?the database}

[ -s "$dump" ] || die "no dump $dump"
service_databases | grep -qx "$database" || die "$database is no database of a service"
[ -z "$(sql -At -c "SELECT 1 FROM pg_database WHERE datname = '$scratch'")" ] || die "$scratch exists already: look at it, then drop it"

sql -c "CREATE DATABASE $scratch" -c "REVOKE ALL ON DATABASE $scratch FROM PUBLIC"
# A dump of the server is one database after the other: a line that connects to it, what is in it, a closing comment.
gunzip -c "$dump" | awk -v begin="\\\\connect $database" '
  $0 == begin { inside = 1; found = 1; next }
  inside && /^-- PostgreSQL database dump complete/ { inside = 0 }
  inside
  END { if (!found) print "SELECT 1/0; -- no such database in this dump" }' | sql -d "$scratch" --single-transaction > /dev/null \
  || die "$database could not be read from $(basename "$dump"); drop $scratch before the next try"
# Read by tenant.sh, so a tenant never goes back into another service's database.
sql -c "COMMENT ON DATABASE $scratch IS '$database'"

echo "$database of $(basename "$dump") is in $scratch"
