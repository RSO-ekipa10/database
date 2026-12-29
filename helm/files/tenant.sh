#!/bin/sh
# One tenant (an organization), apart from all the others. A service keeps a tenant in the schema tenant_<id without
# dashes> and in the rows of its shared tables that have a tenant_id.
#   tenant.sh restore <tenant id> <database>   puts the tenant back as it is in restore_check (restore-database.sh),
#                                              but whether it is suspended stays as it is now
#   tenant.sh remove <tenant id>               deletes the tenant from the database of every service
# Each database changes in one transaction, or not at all. README.md, "One organization", says what comes before and
# after. Environment: that of lib.sh.
# shellcheck source=helm/files/lib.sh
. "$(dirname "$0")/lib.sh"
export PGAPPNAME=database-tenant
usage="usage: tenant.sh restore <tenant id> <database> | tenant.sh remove <tenant id>"
command=${1:-} tenant=${2:-}

# Checked, because the statements below hold it as it is.
echo "$tenant" | grep -Eqx '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' || die "$usage"
schema=tenant_$(echo "$tenant" | tr -d -)

# The shared tables of a database that name a tenant, each behind the ones it refers to, or with "DESC" the other way
# round: rows go in in the first order and out in the second. None in a database without the schema "shared" (Keycloak's).
tables_of() {
  sql -At -d "$1" -c "WITH RECURSIVE named AS (
      SELECT c.oid, quote_ident(c.relname) AS name FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid
      WHERE c.relnamespace = to_regnamespace('shared') AND c.relkind = 'r' AND a.attname = 'tenant_id' AND NOT a.attisdropped
    ), behind AS (
      SELECT oid, 0 AS depth FROM named
      UNION
      SELECT f.conrelid, depth + 1 FROM behind JOIN pg_constraint f ON f.contype = 'f' AND f.confrelid = behind.oid AND f.conrelid <> f.confrelid
      WHERE f.conrelid IN (SELECT oid FROM named) AND depth < 50
    )
    SELECT name FROM named JOIN behind USING (oid) GROUP BY name ORDER BY max(depth) ${2:-}, name"
}

# The shared tables that say whether a tenant is suspended. A service learns it from an event that does not come again.
status_tables() {
  sql -At -d "$1" -c "SELECT quote_ident(c.relname) FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid
    WHERE c.relnamespace = to_regnamespace('shared') AND c.relkind = 'r' AND a.attname IN ('tenant_id', 'status', 'status_version') AND NOT a.attisdropped
    GROUP BY c.relname HAVING count(*) = 3 ORDER BY 1"
}

restore() {
  database=${1:-}
  [ -n "$database" ] || die "$usage"
  from=$(sql -At -c "SELECT shobj_description(oid, 'pg_database') FROM pg_database WHERE datname = '$scratch'")
  [ "$from" = "$database" ] || die "$scratch holds ${from:-nothing}, not $database: run restore-database.sh first"
  tables=$(tables_of "$scratch")
  known=
  for table in $tables; do
    known=$known$(sql -At -d "$scratch" -c "SELECT 1 FROM shared.$table WHERE tenant_id = '$tenant' LIMIT 1")
  done
  [ -n "$known" ] || die "the backup of $database does not know the tenant $tenant"
  with_status=$(status_tables "$database")
  # Asked before the first change and each on a line of its own: inside the block a question that fails is an empty answer,
  # and the tenant would be deleted and not put back.
  other_way=$(tables_of "$scratch" DESC)
  has_schema=$(sql -At -d "$scratch" -c "SELECT to_regnamespace('$schema')")

  # Whatever cannot be read ends the transaction instead of being left out.
  {
    echo "SET LOCAL lock_timeout = '10s';"
    echo "SET LOCAL client_min_messages = warning;"
    echo "CREATE TEMP TABLE kept (name text, status text, status_version integer);"
    for table in $with_status; do
      echo "INSERT INTO pg_temp.kept SELECT '$table', status, status_version FROM shared.$table WHERE tenant_id = '$tenant';"
    done
    echo "DROP SCHEMA IF EXISTS $schema CASCADE;"
    for table in $other_way; do
      echo "DELETE FROM shared.$table WHERE tenant_id = '$tenant';"
    done
    if [ -n "$has_schema" ]; then
      pg_dump -w -d "$scratch" --schema="$schema" || echo "SELECT 1/0; -- the schema could not be read"
    fi
    for table in $tables; do
      echo "COPY shared.$table FROM stdin;"
      failed=
      sql -d "$scratch" -c "COPY (SELECT * FROM shared.$table WHERE tenant_id = '$tenant') TO stdout" || failed=1
      echo '\.'
      [ -z "$failed" ] || echo "SELECT 1/0; -- the rows could not be read"
    done
    for table in $with_status; do
      echo "UPDATE shared.$table AS t SET status = k.status, status_version = k.status_version FROM pg_temp.kept k WHERE k.name = '$table' AND t.tenant_id = '$tenant';"
    done
  } | sql -d "$database" --single-transaction > /dev/null || die "nothing was changed in $database"
  echo "$database: $tenant is as it was in the backup"
}

remove() {
  status=$(sql -At -d tenants -c "SELECT status FROM shared.tenants WHERE id = '$tenant'")
  [ "$status" = suspended ] || die "the tenant $tenant is ${status:-unknown}: only a suspended one can be removed"
  version=$(sql -At -d tenants -c "SELECT status_version FROM shared.tenants WHERE id = '$tenant'")
  # A service with a status change still to read would make the tenant's schema again when it does. "suspended" alone may
  # be the time before the last.
  for database in $(service_databases); do
    with_status=$(status_tables "$database")
    for table in $with_status; do
      status=$(sql -At -d "$database" -c "SELECT status || ' at change ' || status_version || ' of $version' FROM shared.$table
        WHERE tenant_id = '$tenant' AND (status <> 'suspended' OR status_version < $version)")
      [ -z "$status" ] || die "in $database the tenant $tenant is still $status: wait until the service has read the suspension"
      # Nothing to refuse: a second run finds the tenant gone. In a first one the service has not even read that it exists.
      known=$(sql -At -d "$database" -c "SELECT 1 FROM shared.$table WHERE tenant_id = '$tenant'")
      [ -n "$known" ] || echo "$database: does not know the tenant"
    done
  done
  for database in $(service_databases); do
    tables=$(tables_of "$database" DESC)
    [ -n "$tables" ] || continue
    {
      echo "SET LOCAL lock_timeout = '10s';"
      echo "SET LOCAL client_min_messages = warning;"
      echo "SELECT '$database: ' || count(*) || ' tables of its schema dropped' FROM pg_tables WHERE schemaname = '$schema';"
      echo "DROP SCHEMA IF EXISTS $schema CASCADE;"
      for table in $tables; do
        echo "WITH gone AS (DELETE FROM shared.$table WHERE tenant_id = '$tenant' RETURNING 1)
          SELECT '$database: ' || count(*) || ' rows of $table deleted' FROM gone;"
      done
    } | sql -At -d "$database" --single-transaction || die "$database was not changed, the databases named above were: run it again"
  done
  echo "removed $tenant at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

case "$command" in
  restore) restore "${3:-}" ;;
  remove) remove ;;
  *) die "$usage" ;;
esac
