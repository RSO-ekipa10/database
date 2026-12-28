#!/bin/sh
# The access test ("helm test", templates/tests/access-test.yaml). Every role of roles.conf logs in with its password
# from the Secret and must
#   - reach its own database as a plain login (not a superuser, no CREATEDB, no CREATEROLE, and bound by the row-level
#     security that keeps the tenants apart), with the limit on its connections that the list gives it;
#   - own that database when it is a service's role ("owner"), or hold nothing on it but CONNECT when it is an extra
#     role ("connect");
#   - be refused on every other database of the list, on postgres and on template1 with PostgreSQL's "permission
#     denied for database". Any other error (a wrong password, no server) counts as a failure, not as a refusal.
# Each role needs one free connection: at its CONNECTION LIMIT a role is turned away everywhere before its rights are
# looked at, and the test names that cause instead of a misleading one. Exits 1 when anything failed; prints no
# password.
#
# Environment: PGHOST, PGPORT; ROLES_CONF and SECRETS_DIR when not the defaults.
set -eu

roles_conf=${ROLES_CONF:-/etc/postgres-setup/roles.conf}
secrets_dir=${SECRETS_DIR:-/run/secrets/database}
: "${PGHOST:?}"
export PGCONNECT_TIMEOUT=5 PGAPPNAME=database-access-test

# The network rules of a new Pod hold a moment after it starts: its first connection may be refused.
waited=0
until pg_isready -q; do
  if [ "$waited" -ge 30 ]; then
    echo "no server at $PGHOST:${PGPORT:-5432} after $waited s" >&2
    exit 1
  fi
  sleep 1
  waited=$((waited + 1))
done

failures=0
fail() {
  echo "FAIL $*"
  failures=$((failures + 1))
}

# As $1 on the database $2, the rows of the query $3 (fields split by spaces), or the error.
query() {
  psql -X -w -At -F ' ' -U "$1" -d "$2" -c "$3" < /dev/null 2>&1
}

every_database="$(awk '$3 == "owner" { print $2 }' "$roles_conf") postgres template1"

while read -r role database grant key limit; do
  case "$role" in '' | '#'*) continue ;; esac
  if [ ! -s "$secrets_dir/$key" ]; then
    fail "$role: the Secret has no value for $key"
    continue
  fi
  PGPASSWORD=$(cat "$secrets_dir/$key")
  export PGPASSWORD

  if ! facts=$(query "$role" "$database" "SELECT r.rolsuper OR r.rolcreatedb OR r.rolcreaterole OR r.rolreplication OR r.rolbypassrls,
      pg_get_userbyid(d.datdba), has_database_privilege(d.oid, 'CREATE') OR has_database_privilege(d.oid, 'TEMPORARY'), r.rolconnlimit
      FROM pg_roles r JOIN pg_database d ON d.datname = current_database() WHERE r.rolname = current_user"); then
    case "$facts" in
      *'too many connections for role'*)
        fail "$role: all $limit connections of the role are in use, so nothing could be checked; lower the service's pool or raise its connectionLimit" ;;
      *) fail "$role: cannot reach its database $database: $facts" ;;
    esac
    continue
  fi
  # elevated, owner of the database, CREATE or TEMPORARY on it, the limit on its connections
  # shellcheck disable=SC2086 # split on purpose
  set -- $facts
  [ "$1" = f ] || fail "$role: more than a plain login (superuser, CREATEDB, CREATEROLE, REPLICATION or BYPASSRLS)"
  [ "$4" = "$limit" ] || fail "$role: a limit of $4 connections instead of $limit"
  if [ "$grant" = owner ]; then
    [ "$2" = "$role" ] || fail "$role: $database belongs to $2"
  elif [ "$2" = "$role" ] || [ "$3" != f ]; then
    fail "$role: more than CONNECT on $database (owner $2, CREATE or TEMPORARY $3)"
  fi

  refused=0
  for other in $every_database; do
    [ "$other" = "$database" ] && continue
    if answer=$(query "$role" "$other" 'SELECT 1'); then
      fail "$role: reached the database $other"
      continue
    fi
    case "$answer" in
      *'permission denied for database'*) refused=$((refused + 1)) ;;
      *) fail "$role on $other: turned away, but not for lack of the right: $answer" ;;
    esac
  done
  echo "ok $role ($grant of $database): refused on $refused other databases"
done < "$roles_conf"
unset PGPASSWORD

if [ "$failures" -gt 0 ]; then
  echo "access test failed: $failures problems"
  exit 1
fi
echo "access test passed"
