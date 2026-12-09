#!/usr/bin/env bash
# Dumps this Mac's MySQL and Postgres to BACKUP_DIR when the newest complete backup is older than
# BACKUP_INTERVAL_HOURS, then removes complete backups older than BACKUP_KEEP_DAYS, always keeping the newest two.
# Settings come from the environment, then clinic/.env; defaults ~/bahmni-backups, 6 hours, 7 days.
# LaunchDaemon com.bahmni.backup (clinic/install/hostdb.sh) runs it at boot and hourly: an hourly trigger with an
# age test keeps working on a Mac that loses power every few hours, where a 6-hour timer would never fire.
#
# Each backup is written to <YYYY-MM-DD_HHMM>.partial, renamed when every dump succeeded, then marked COMPLETE,
# so a power cut never leaves something that looks like a good backup. A failed run leaves its reason in
# BACKUP_DIR/LAST_ERROR (bahmni-monitoring shows it); a good run removes that file.
#
#   scripts/backup-databases.sh          back up when one is due
#   scripts/backup-databases.sh --now    back up now
#
# Restore (stop the application containers first; afterwards the Debezium slots and Kafka Connect offsets do not
# match the restored data, so the clinic needs a re-sync with the hub):
#   B=~/bahmni-backups/<YYYY-MM-DD_HHMM>
#   gunzip -c $B/mysql-all.sql.gz | /opt/homebrew/opt/mysql@8.0/bin/mysql --socket=clinic/db/mysql.sock -uroot -p
#   /opt/homebrew/opt/postgresql@16/bin/psql -h clinic/db -U postgres < $B/pg-globals.sql
#   /opt/homebrew/opt/postgresql@16/bin/pg_restore -h clinic/db -U postgres -d odoo --clean --if-exists $B/pg-odoo.dump
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLINIC_DIR="${CLINIC_DIR:-$(cd "${HERE}/.." && pwd)}"; export CLINIC_DIR
. "${HERE}/db.sh"

ROOT="$(db_secret BACKUP_DIR)"; ROOT="${ROOT:-${HOME}/bahmni-backups}"
INTERVAL_H="$(db_secret BACKUP_INTERVAL_HOURS)"; INTERVAL_H="${INTERVAL_H:-6}"
KEEP_DAYS="$(db_secret BACKUP_KEEP_DAYS)"; KEEP_DAYS="${KEEP_DAYS:-7}"
MIN_FREE_GB=25
umask 077   # the dumps hold patient data
mkdir -p "$ROOT"

log(){ printf '%s backup: %s\n' "$(date '+%F %T')" "$*"; }
die(){ printf '%s %s\n' "$(date '+%F %T')" "$*" > "${ROOT}/LAST_ERROR"; log "FAILED: $*"; exit 1; }

shlock -f "${ROOT}/.lock" -p $$ || exit 0   # another run is still going
trap 'rm -f "${ROOT}/.lock"' EXIT

complete_sets(){ for d in "$ROOT"/20??-??-??_????; do [ -f "$d/COMPLETE" ] && printf '%s\n' "$d"; done; return 0; }

newest="$(complete_sets | sort | tail -1)"
if [ "${1:-}" != --now ] && [ -n "$newest" ]; then
  age_s=$(( $(date +%s) - $(stat -f %m "${newest}/COMPLETE") ))
  [ "$age_s" -ge "$(awk -v h="$INTERVAL_H" 'BEGIN{printf "%d", h*3600}')" ] || exit 0
fi

t0=$(date +%s)
for _ in $(seq 1 60); do mysql_ready && pg_ready && break; sleep 10; done   # right after boot the servers may still be starting
mysql_ready || die "MySQL on this Mac is not answering"
pg_ready || die "Postgres on this Mac is not answering"

free_gb="$(df -g "$ROOT" | awk 'NR==2{print $4}')"
[ "$free_gb" -ge "$MIN_FREE_GB" ] || die "not enough free disk space (${free_gb} GB, needs ${MIN_FREE_GB})"

target="${ROOT}/$(date +%Y-%m-%d_%H%M)"; work="${target}.partial"
rm -rf "$work"; mkdir -p "$work"
err="${work}/errors.log"
why(){ grep -v 'Using a password' "$err" | tail -3 | tr '\n' ' '; }

MYSQL_PWD="$(db_secret MYSQL_ROOT_PASSWORD)" "$(mysql_bin mysqldump)" --socket="${MYSQL_SOCK}" -uroot --all-databases \
  --single-transaction --routines --triggers --events 2>"$err" | gzip -6 > "${work}/mysql-all.sql.gz" \
  || die "mysqldump failed: $(why)"
dbs="$(pg_su -d postgres -Atc "SELECT datname FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres'" 2>"$err")" \
  || die "could not list the Postgres databases: $(why)"
for db in $dbs; do
  "$(pg_bin pg_dump)" -h "${PG_SOCK_DIR}" -U postgres -Fc -f "${work}/pg-${db}.dump" "$db" 2>"$err" || die "pg_dump ${db} failed: $(why)"
done
"$(pg_bin pg_dumpall)" -h "${PG_SOCK_DIR}" -U postgres --globals-only -f "${work}/pg-globals.sql" 2>"$err" \
  || die "pg_dumpall --globals-only failed: $(why)"
for f in "$work"/*; do [ -s "$f" ] || [ "$f" = "$err" ] || die "$(basename "$f") is empty"; done
rm -f "$err"

mv "$work" "$target"
date '+%FT%T' > "${target}/COMPLETE"
rm -f "${ROOT}/LAST_ERROR"
log "ok in $(( $(date +%s) - t0 ))s: ${target}"

complete_sets | sort | sed '$d' | sed '$d' | while IFS= read -r d; do
  if [ -n "$(find "${d}/COMPLETE" -mtime "+${KEEP_DAYS}")" ]; then rm -rf "$d"; log "removed ${d##*/}"; fi
done
find "$ROOT" -maxdepth 1 -name '20??-??-??_????.partial' -mtime +0 -exec rm -rf {} + 2>/dev/null || true
