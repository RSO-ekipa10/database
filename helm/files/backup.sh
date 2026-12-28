#!/bin/sh
# The nightly backup (templates/backup-cronjob.yaml): every role and database of the server in one compressed SQL
# file, chance-<UTC time>.sql.gz, and only the newest KEEP of them. A dump is written under another name and gets its
# own only when it is complete, so whatever is called .sql.gz can be restored. Prints the file's name and size and
# nothing of what is in it: the data of all services and the password hashes of all roles.
#
# Environment: that of lib.sh, BACKUP_DIR, and KEEP (default 7).
# shellcheck source=helm/files/lib.sh
. "$(dirname "$0")/lib.sh"
: "${BACKUP_DIR:?}"
keep=${KEEP:-7}
export PGAPPNAME=database-backup
umask 077

waited=0
until pg_isready -q; do
  [ "$waited" -lt 60 ] || die "no server at $PGHOST:${PGPORT:-5432} after $waited s"
  sleep 2
  waited=$((waited + 2))
done

# What a run that was cut off has left.
rm -f "$BACKUP_DIR"/chance-*.part

name="chance-$(date -u +%Y%m%dT%H%M%SZ).sql.gz"
pg_dumpall -w | gzip > "$BACKUP_DIR/$name.part"
# Read once to its end, and every database is in it: pg_dumpall passes over one that lets nobody in at that moment
# (replace-database.sh), without a word.
written=$(gunzip -c "$BACKUP_DIR/$name.part" | sed -n 's/^\\connect //p')
for database in $(service_databases); do
  case "
$written
" in
    *"
$database
"*) ;;
    *) die "the dump has no database $database" ;;
  esac
done
mv "$BACKUP_DIR/$name.part" "$BACKUP_DIR/$name"

# The names sort by time. Only after the new dump is complete: failing backups must not use up the good ones.
find "$BACKUP_DIR" -maxdepth 1 -name 'chance-*.sql.gz' | sort -r | tail -n "+$((keep + 1))" | while read -r old; do
  rm -f -- "$old"
  echo "deleted $(basename "$old")"
done

echo "wrote $name ($(du -h "$BACKUP_DIR/$name" | cut -f1))"
