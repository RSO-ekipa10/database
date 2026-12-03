#!/bin/sh
# The setup Job (templates/setup-job.yaml): brings every login role and database of roles.conf in line, as the
# superuser, after each deploy. It creates and alters but never drops, so a second run changes nothing that is
# already right. On every run it
#   - creates a missing role, and sets again its password from the Secret (that is how a rotated password lands), its
#     connection limit and the attributes of a plain login;
#   - creates a missing database, gives it to its service's role and takes every right on it from PUBLIC, so nobody
#     else may even connect;
#   - lets an extra role ("connect") connect to its service's database, and nothing more;
#   - closes the maintenance database postgres and template1 to PUBLIC too (PUBLIC keeps CONNECT and TEMPORARY there
#     otherwise; CREATE DATABASE copies template1 without connecting to it).
# A password goes from the Secret's file into the environment and from there into psql (\getenv): never into an
# argument, and with statement logging off and terse errors never into a log either.
#
# Environment: PGHOST, PGPORT, SUPERUSER, SUPERUSER_PASSWORD_KEY; ROLES_CONF and SECRETS_DIR when not the defaults.
set -eu

roles_conf=${ROLES_CONF:-/etc/postgres-setup/roles.conf}
secrets_dir=${SECRETS_DIR:-/run/secrets/database}
: "${PGHOST:?}" "${SUPERUSER:?}" "${SUPERUSER_PASSWORD_KEY:?}"
export PGUSER="$SUPERUSER" PGDATABASE=postgres PGCONNECT_TIMEOUT=5 PGAPPNAME=database-setup

secret() {
  if [ ! -s "$secrets_dir/$1" ]; then
    echo "the Secret has no value for $1: add it to DATABASE_ENV" >&2
    exit 1
  fi
  cat "$secrets_dir/$1"
}

sql() {
  psql -X -q -w -v ON_ERROR_STOP=1 -v VERBOSITY=terse -v SHOW_CONTEXT=never "$@"
}

PGPASSWORD=$(secret "$SUPERUSER_PASSWORD_KEY")
export PGPASSWORD

# On a first install the server may still be in initdb.
waited=0
until pg_isready -q; do
  if [ "$waited" -ge 120 ]; then
    echo "no server at $PGHOST:${PGPORT:-5432} after $waited s" >&2
    exit 1
  fi
  sleep 2
  waited=$((waited + 2))
done

# Roles first, so that each database can name its owner.
while read -r role database grant key limit; do
  case "$role" in '' | '#'*) continue ;; esac
  ROLE_PASSWORD=$(secret "$key")
  export ROLE_PASSWORD
  sql -v role="$role" -v limit="$limit" << 'SQL'
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
SELECT NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'role') AS missing \gset
\if :missing
CREATE ROLE :"role" LOGIN;
\echo created role :role
\endif
\getenv password ROLE_PASSWORD
ALTER ROLE :"role" WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
  CONNECTION LIMIT :limit PASSWORD :'password';
\unset password
\echo role :role: password, limit and attributes set
SQL
  unset ROLE_PASSWORD
done < "$roles_conf"

# Then each service's database, owned by its role and closed to everybody else.
while read -r role database grant key limit; do
  [ "$grant" = owner ] || continue
  sql -v role="$role" -v database="$database" << 'SQL'
SELECT NOT EXISTS (SELECT FROM pg_database WHERE datname = :'database') AS missing \gset
\if :missing
CREATE DATABASE :"database" OWNER :"role";
\echo created database :database
\endif
ALTER DATABASE :"database" OWNER TO :"role";
REVOKE ALL ON DATABASE :"database" FROM PUBLIC;
\echo database :database: owned by :role, closed to PUBLIC
SQL
done < "$roles_conf"

# Extra roles: CONNECT to their service's database; the service's migrations grant the rest.
while read -r role database grant key limit; do
  [ "$grant" = connect ] || continue
  sql -v role="$role" -v database="$database" << 'SQL'
GRANT CONNECT ON DATABASE :"database" TO :"role";
\echo role :role may connect to :database
SQL
done < "$roles_conf"

sql << 'SQL'
REVOKE ALL ON DATABASE postgres FROM PUBLIC;
REVOKE ALL ON DATABASE template1 FROM PUBLIC;
SQL

echo "setup done: the roles and databases of roles.conf are in place"
