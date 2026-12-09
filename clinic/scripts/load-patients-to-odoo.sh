#!/usr/bin/env bash
# Copy this clinic's patients that are missing in Odoo into Odoo as customers.
#
# Why: when Odoo was set up, park-feed-markers.sh moved odoo-connect's patient-feed bookmark to the newest
# entry, so patients registered before then never became Odoo customers. A sale order for such a patient
# fails with "Patient Id not found in Odoo", and odoo-connect cannot retry a failed sale order.
#
# How: for each of this clinic's patients (preferred identifier starts with MRN_PREFIX from .env) without an
# Odoo customer, it queues the patient's latest OpenMRS patient-feed event in odoo-connect's failed_events
# table. odoo-connect retries failed events every cycle through its normal customer path (the same OpenMRS
# fetch, address mapping and Odoo call as for a new registration), then deletes the row.
#
# At most BATCH events are queued at once: odoo-connect stops reading a feed once it has
# openerp.maxFailedEvents (1000) failed events. Queued rows are tagged "bulk-load" in error_message.
# Safe to stop and re-run: patients already in Odoo, or already queued, are skipped.
#
#   scripts/load-patients-to-odoo.sh             load all missing patients
#   LIMIT=20 scripts/load-patients-to-odoo.sh    load at most 20 (a trial)
#   DRY=1 scripts/load-patients-to-odoo.sh       only count what would be loaded
#   FAST=0 scripts/load-patients-to-odoo.sh      do not speed up odoo-connect (see below)
#
# Speed: odoo-connect retries failed patient events 5 at a time every 30 s (hard-coded), about 10 patients a
# minute. With FAST=1 (the default) the loader sets that job to every 2 s (about 150 a minute) in the running
# odoo-connect container for the duration of the load, and puts the original back when it ends, also on failure.
# The original is kept in the container as jobs-context.xml.orig; recreating the container also restores it.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLINIC_DIR="${CLINIC_DIR:-$(cd "${HERE}/.." && pwd)}"; export CLINIC_DIR
. "${HERE}/../install/lib.sh"
E="${CLINIC_DIR}/.env"
[ -f "$E" ] || fail "no ${E}"

PREFIX="${PREFIX:-$(env_get "$E" MRN_PREFIX)}"
[[ "$PREFIX" =~ ^[A-Za-z0-9]+$ ]] || fail "MRN_PREFIX in ${E} is empty or unusual: '${PREFIX}'"
MYSQL_PWD="$(env_get "$E" MYSQL_ROOT_PASSWORD)"; export MYSQL_PWD
OMRS_DB="$(env_get "$E" OPENMRS_DB_NAME)"; OMRS_DB="${OMRS_DB:-openmrs}"
ODOO_DB="$(env_get "$E" ODOO_DB_NAME)"; ODOO_DB="${ODOO_DB:-odoo}"
PG_USER="$(env_get "$E" POSTGRES_SUPERUSER)"; PG_USER="${PG_USER:-postgres}"
PGPASSWORD="$(env_get "$E" POSTGRES_SUPERUSER_PASSWORD)"; export PGPASSWORD
BATCH="${BATCH:-200}"; LIMIT="${LIMIT:-0}"; DRY="${DRY:-0}"; INTERVAL="${INTERVAL:-15}"; FAST="${FAST:-1}"
(( BATCH > 0 && BATCH <= 500 )) || fail "BATCH must be 1-500 (odoo-connect stops a feed at 1000 failed events)"

[ -n "${CT:-}" ] || setup_compose
MY="${COMPOSE_PROJECT_NAME}-bahmni-mysql-1"; PGC="${COMPOSE_PROJECT_NAME}-bahmni-postgres-1"
OC="${COMPOSE_PROJECT_NAME}-odoo-connect-1"
FEED="http://openmrs:8080/openmrs/ws/atomfeed/patient/recent"
TAG="bulk-load: patient missing in Odoo"

running(){ [ "$(ct inspect --format '{{.State.Running}}' "$1" 2>/dev/null || printf false)" = true ]; }
for c in "$MY" "$PGC"; do running "$c" || fail "$c is not running"; done
[ "$DRY" = 1 ] || running "$OC" || fail "$OC is not running; it does the actual loading"

my(){ ct exec -i -e MYSQL_PWD "$MY" mysql -uroot -N -B "$OMRS_DB" "$@"; }
pg(){ ct exec -i -e PGPASSWORD "$PGC" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$ODOO_DB" -At "$@"; }

# The feed's bookmark must exist (the job reads from it); the feed URI must match what odoo-connect uses.
[ "$(pg -c "SELECT count(*) FROM markers WHERE feed_uri='${FEED}'")" = 1 ] || fail "no odoo-connect bookmark for ${FEED}"

# One loader at a time (install task 096 runs it too).
LOCK="${HOME}/.load-patients-to-odoo.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  other="$(cat "$LOCK/pid" 2>/dev/null || true)"
  if [ -n "$other" ] && kill -0 "$other" 2>/dev/null; then ok "another loader is running (pid ${other}); nothing to do"; exit 0; fi
  rm -rf "$LOCK"; mkdir "$LOCK" || fail "cannot take ${LOCK}"
fi
echo $$ > "$LOCK/pid"
WORK="$(mktemp -d)"; SPED_UP=0
# odoo-connect's job schedule (Spring), and the one trigger the loader changes.
JOBS_XML="WEB-INF/classes/jobs-context.xml"; TRIGGER="customerFeedfailedJobTrigger"; FAST_CRON="0/2 * * * * ?"
jobs_xml(){ printf '%s/%s' "$(ct exec "$OC" sh -c 'printf %s "$WAR_DIRECTORY"')" "$JOBS_XML"; }
trigger_cron(){ # FILE -> the cronExpression of ${TRIGGER} in it
  ct exec "$OC" cat "$1" | awk -v t="$TRIGGER" '
      index($0, "id=\"" t "\"") { in_t = 1 }
      in_t && /cronExpression/ { match($0, /value="[^"]*"/); print substr($0, RSTART + 7, RLENGTH - 8); exit }'
}
speed_up(){ # every 2 s instead of every 30 s; keeps the original once as .orig
  local f; f="$(jobs_xml)"
  ct exec "$OC" sh -c "test -f '$f.orig' || cp -p '$f' '$f.orig'" || { warn "cannot back up ${f}; loading at normal speed"; return 0; }
  # Edit on the host: only the cronExpression inside the ${TRIGGER} bean changes.
  ct exec "$OC" cat "$f.orig" | awk -v t="$TRIGGER" -v c="$FAST_CRON" '
      index($0, "id=\"" t "\"") { in_t = 1 }
      in_t && /cronExpression/ { sub(/value="[^"]*"/, "value=\"" c "\""); in_t = 0 }
      { print }' | ct exec -i "$OC" sh -c "cat > '$f.new' && mv '$f.new' '$f'"
  if [ "$(trigger_cron "$f")" = "$FAST_CRON" ]; then
    SPED_UP=1; ct restart "$OC" >/dev/null; ok "odoo-connect sped up for the load (patient retries every 2 s; restored at the end)"
  else
    ct exec "$OC" sh -c "cp -p '$f.orig' '$f'"; warn "could not change ${TRIGGER} in ${f}; loading at normal speed"
  fi
}
restore_speed(){
  [ "$SPED_UP" = 1 ] || return 0
  local f; f="$(jobs_xml)"
  ct exec "$OC" sh -c "cp -p '$f.orig' '$f'" && ct restart "$OC" >/dev/null \
    && ok "odoo-connect back to its normal schedule" \
    || warn "could not restore odoo-connect's schedule: copy ${f}.orig over ${f} in ${OC} and restart it"
  SPED_UP=0
}
trap 'restore_speed; rm -rf "$WORK" "$LOCK"' EXIT
trap 'exit 130' INT TERM

begin_task "Finding ${PREFIX} patients missing in Odoo"
# This clinic's patients with their latest patient-feed event: uuid, event uuid, event content.
# Most recently seen patients first, so the ones likely to come back are in Odoo soonest.
my > "$WORK/patients.tsv" <<SQL
SELECT le.puuid, er.uuid, er.object
FROM (SELECT SUBSTRING_INDEX(SUBSTRING_INDEX(object, '/patient/', -1), '?', 1) AS puuid, MAX(id) AS id
      FROM event_records WHERE category = 'patient' GROUP BY puuid) le
JOIN event_records er ON er.id = le.id
JOIN person pe ON pe.uuid = le.puuid
JOIN patient p ON p.patient_id = pe.person_id AND p.voided = 0
LEFT JOIN (SELECT patient_id, MAX(encounter_datetime) AS seen FROM encounter WHERE voided = 0 GROUP BY patient_id) e
       ON e.patient_id = p.patient_id
WHERE EXISTS (SELECT 1 FROM patient_identifier pi
              WHERE pi.patient_id = p.patient_id AND pi.preferred = 1 AND pi.voided = 0
                AND pi.identifier LIKE '${PREFIX}%')
ORDER BY e.seen IS NULL, e.seen DESC, p.date_created DESC;
SQL
total_local="$(my -e "SELECT COUNT(DISTINCT p.patient_id) FROM patient p JOIN patient_identifier pi ON pi.patient_id = p.patient_id
  AND pi.preferred = 1 AND pi.voided = 0 AND pi.identifier LIKE '${PREFIX}%' WHERE p.voided = 0")"
pg -c "SELECT uuid FROM res_partner WHERE uuid IS NOT NULL" | sort -u > "$WORK/in_odoo"
pg -c "SELECT substring(event_content from '/patient/([0-9a-f-]{36})') FROM failed_events
       WHERE feed_uri='${FEED}'" | sort -u > "$WORK/queued"
# Missing = has an event, not in Odoo, not already queued. Only well-formed values go on.
cat "$WORK/in_odoo" "$WORK/queued" > "$WORK/skip"
awk -F'\t' 'NR==FNR{skip[$1]=1; next}
  ($1 in skip) {next}
  $1 ~ /^[0-9a-f-]+$/ && length($1) == 36 && $2 ~ /^[0-9a-f-]+$/ && length($2) == 36 &&
  $3 == "/openmrs/ws/rest/v1/patient/" $1 "?v=full" {print}' \
  "$WORK/skip" "$WORK/patients.tsv" > "$WORK/missing.tsv"
with_event="$(wc -l < "$WORK/patients.tsv" | tr -d ' ')"
missing="$(wc -l < "$WORK/missing.tsv" | tr -d ' ')"
info "${PREFIX} patients in OpenMRS: ${total_local}; with a patient-feed event: ${with_event}"
info "already in Odoo or already queued: $(( with_event - missing )); to load: ${missing}"
(( total_local > with_event )) && warn "$(( total_local - with_event )) ${PREFIX} patients have no patient-feed event and cannot be loaded this way"
if [ "$LIMIT" -gt 0 ] && [ "$missing" -gt "$LIMIT" ]; then head -n "$LIMIT" "$WORK/missing.tsv" > "$WORK/m" && mv "$WORK/m" "$WORK/missing.tsv"; missing="$LIMIT"; info "LIMIT=${LIMIT}: loading ${missing}"; fi
[ "$DRY" = 1 ] && { ok "dry run: nothing queued"; exit 0; }
[ "$missing" = 0 ] && { ok "nothing to load"; exit 0; }

[ "$FAST" = 1 ] && speed_up
begin_task "Queueing patients for odoo-connect (at most ${BATCH} at a time)"
pending(){ pg -c "SELECT count(*) FROM failed_events WHERE feed_uri='${FEED}' AND error_message LIKE '${TAG}%' AND retries < 5"; }
customers(){ pg -c "SELECT count(*) FROM res_partner WHERE ref LIKE '${PREFIX}%'"; }
start_customers="$(customers)"; start=$(date +%s); next=1
while :; do
  p="$(pending)"
  if (( next <= missing )) && (( p < BATCH )); then
    n=$(( BATCH - p )); last=$(( next + n - 1 )); (( last > missing )) && last=$missing
    sed -n "${next},${last}p" "$WORK/missing.tsv" | awk -F'\t' -v feed="$FEED" -v tag="$TAG" '
      BEGIN{print "INSERT INTO failed_events (feed_uri, failed_at, error_message, event_id, event_content, error_hash_code, title, retries, tags) VALUES"}
      {printf "%s(%c%s%c, now(), %c%s%c, %ctag:atomfeed.ict4h.org:%s%c, %c%s%c, 0, %cPatient%c, 0, %cpatient%c)", (NR>1?",\n":""), 39,feed,39, 39,tag,39, 39,$2,39, 39,$3,39, 39,39, 39,39}
      END{print ";"}' | pg -f - >/dev/null
    next=$(( last + 1 )); p="$(pending)"
  fi
  done_n=$(( $(customers) - start_customers )); el=$(( $(date +%s) - start ))
  rate="$(awk -v d="$done_n" -v s="$el" 'BEGIN{printf "%.1f", (s>0? d*60/s : 0)}')"
  info "$(date '+%H:%M:%S')  created ${done_n}/${missing}  queued now ${p}  (${rate}/min)"
  (( next > missing )) && (( p == 0 )) && break
  sleep "$INTERVAL"
done

gave_up="$(pg -c "SELECT count(*) FROM failed_events WHERE feed_uri='${FEED}' AND error_message LIKE '${TAG}%' AND retries >= 5")"
ok "created $(( $(customers) - start_customers )) customers in $(( ($(date +%s) - start) / 60 )) min"
(( gave_up > 0 )) && warn "${gave_up} patients failed 5 times and were left in failed_events (error_message starts '${TAG}'); see odoo-connect's log"
exit 0
