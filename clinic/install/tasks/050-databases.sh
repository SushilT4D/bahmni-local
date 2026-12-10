#!/usr/bin/env bash
# Readies MySQL and Postgres on this Mac (task 010 runs them), loads each database -- from the old podman volumes
# when this clinic ran its databases in containers, otherwise from the seed -- unless it is already there,
# records the id floors, then creates the application and sync users and publications.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
begin_task "50 · databases"
[ "${DRY}" = 1 ] && { info "would: set the MySQL root and Postgres superuser passwords on this Mac's servers; copy openmrs, odoo and openelis from the old bahmni-mysql / bahmni-postgres volumes when the Mac's servers lack them, otherwise restore from ${SEED_DIR:-the seed (none given)} each database that is not there yet; record the obs and orders floors in .install-state (kept if already recorded); create the openmrs and sync users, roles and publications"; exit 0; }
setup_compose; cd "${CLINIC_DIR}"
E="${CLINIC_DIR}/.env"; set -a; . "$E"; set +a
. "${INSTALL_DIR}/hostdb.sh"

hostdb_wait mysql 120 && hostdb_wait postgres 120 || fail "MySQL or Postgres on this Mac is not answering: launchctl print system/${MYSQL_DAEMON_LABEL} (or ${POSTGRES_DAEMON_LABEL}); tail ~/Library/Logs/bahmni-mysql.err ~/Library/Logs/bahmni-postgres.err; task 010 sets them up"
# A data directory made by task 010 has a root with no password yet.
if ! mysql_ready && [ "$(MYSQL_PWD='' "$(mysql_bin mysql)" --socket="${MYSQL_SOCK}" -uroot -N -e 'select 1' 2>/dev/null)" = 1 ]; then
  printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" "${MYSQL_ROOT_PASSWORD}" | MYSQL_PWD='' "$(mysql_bin mysql)" --socket="${MYSQL_SOCK}" -uroot \
    || fail "could not set the MySQL root password"
  ok "MySQL root password set from MYSQL_ROOT_PASSWORD"
fi
mysql_ready || fail "MySQL on this Mac refuses root with MYSQL_ROOT_PASSWORD from clinic/.env"
printf "ALTER ROLE postgres WITH PASSWORD '%s';\n" "${POSTGRES_SUPERUSER_PASSWORD}" | pg_su -q -v ON_ERROR_STOP=1 >/dev/null || fail "could not set the Postgres superuser password"
ok "MySQL and Postgres on this Mac answer (data in ${DB_DIR})"

want_mb="$(sed -nE 's/^innodb_buffer_pool_size *= *([0-9]+)M$/\1/p' "${CLINIC_DIR}/config/mysql/sync-tuning.cnf" 2>/dev/null || true)"
pool_now(){ my_root -N -e 'select @@innodb_buffer_pool_size' 2>/dev/null || echo 0; }
if [ -n "$want_mb" ] && [ "$(( $(pool_now) / 1048576 ))" -lt "$want_mb" ]; then
  info "MySQL runs with an older config/mysql/sync-tuning.cnf; restarting it"
  hostdb_restart mysql || fail "MySQL did not come back after its restart: tail ${DB_DIR}/mysqld.err"
fi
got_b="$(pool_now)"
[ -n "$want_mb" ] && [ "$(( ${got_b:-0} / 1048576 ))" -ge "$want_mb" ] && ok "mysql innodb_buffer_pool_size ${want_mb} MB in force (read back from the server)" \
  || fail "mysql buffer pool is $(( ${got_b:-0} / 1048576 )) MB, config/mysql/sync-tuning.cnf says ${want_mb:-?} MB: ${MYSQL_CNF} does not include config/mysql (rerun task 010)"

check_eq "mysql auto_increment_offset" "$(my_root -N -e 'select @@global.auto_increment_offset')" "${BHS_SITE_NUMBER}"

mysql_root(){ my_root -N; }
psql_pg(){ pg_su -v ON_ERROR_STOP=1 -q "$@"; }

# restore-rules:begin

restore_pool_mb(){ mysql_pool_mb "$1" 4096; }   # larger than the node's standing size for the load; put back when it ends
restore_tune_sql(){ # POOL_MB -- SET GLOBAL only: gone at the next restart, never written to the data directory
  printf 'SET GLOBAL innodb_redo_log_capacity=2147483648; SET GLOBAL innodb_buffer_pool_size=%s; SET GLOBAL innodb_flush_log_at_trx_commit=2; SET GLOBAL sync_binlog=0;\n' "$(( $1 * 1048576 ))"
}

restore_revert_sql(){ # POOL_BYTES REDO_BYTES FLUSH SYNC_BINLOG, as read before tuning
  printf 'SET GLOBAL innodb_flush_log_at_trx_commit=%s; SET GLOBAL sync_binlog=%s; SET GLOBAL innodb_buffer_pool_size=%s; SET GLOBAL innodb_redo_log_capacity=%s;\n' "$3" "$4" "$1" "$2"
}

restore_state(){ # PERSON_EXISTS(0|1) DONE_MARKER(0|1) DB_TABLES DUMP_TABLES -> restore | skip | adopt | interrupted
  if [ "$1" != 1 ]; then echo restore
  elif [ "$2" = 1 ]; then echo skip
  elif [ "${4:-0}" -gt 0 ] && [ "${3:-0}" -ge "$4" ]; then echo adopt
  else echo interrupted; fi
}

definer_sql(){
  { grep -oE 'DEFINER=`[^`]+`@`[^`]+`' || true; } | sort -u \
    | sed -E "s/DEFINER=\`([^\`]+)\`@\`([^\`]+)\`/CREATE USER IF NOT EXISTS '\1'@'\2' ACCOUNT LOCK; GRANT ALL ON openmrs.* TO '\1'@'\2';/"
}

# restore-rules:end
D="${SEED_DIR}"
. "${INSTALL_DIR}/state.sh"

# move:begin
# A clinic that ran MySQL and Postgres in podman keeps its data in their volumes. Each database this Mac's server
# lacks is dumped from its volume (a throwaway container with no published ports) and loaded below as the seed would be.
MOVE_DIR="${DB_DIR:?}/move"
old_volume(){ # COMPOSE_VOLUME -> this project's volume of that name, else the one other project's
  local v n
  if ct volume exists "${COMPOSE_PROJECT_NAME}_$1" 2>/dev/null; then printf '%s' "${COMPOSE_PROJECT_NAME}_$1"; return; fi
  v="$(ct volume ls --filter label=com.docker.compose.volume="$1" --format '{{.Name}}' 2>/dev/null || true)"
  n="$(printf '%s\n' "$v" | grep -c . || true)"
  [ "$n" -le 1 ] || fail "several volumes hold a compose $1 ($(printf '%s' "$v" | tr '\n' ' ')): name this clinic's (OLD_MYSQL_VOLUME / OLD_POSTGRES_VOLUME=<name>) and rerun --from 050"
  printf '%s' "$v"
}
OLD_MY_VOL="${OLD_MYSQL_VOLUME:-$(old_volume mysql-data)}"; OLD_MY_VOL="${OLD_MY_VOL:-${COMPOSE_PROJECT_NAME}_mysql-data}"
OLD_PG_VOL="${OLD_POSTGRES_VOLUME:-$(old_volume postgres-data)}"; OLD_PG_VOL="${OLD_PG_VOL:-${COMPOSE_PROJECT_NAME}_postgres-data}"
MOVE_MY="${COMPOSE_PROJECT_NAME}-mysql-move"; MOVE_PG="${COMPOSE_PROJECT_NAME}-postgres-move"
move_cleanup(){ ct rm -f "$MOVE_MY" "$MOVE_PG" >/dev/null 2>&1 || true; }
installed_before=0; [ "$(stamp_get STATE)" = SEEDED ] && installed_before=1
pg_loaded(){ # DB -> true when its application tables are there
  local q; case "$1" in odoo) q="to_regclass('public.res_partner')" ;; openelis) q="to_regclass('clinlims.patient')" ;; esac
  [ "$(printf "select %s is not null" "$q" | pg_su -d "$1" -At 2>/dev/null)" = t ]
}
has_openmrs(){ [ "$(printf 'select count(*) from information_schema.tables where table_schema="openmrs" and table_name="person"' | mysql_root)" = 1 ]; }
# Each table's row count is read from the old server right after its dump (<db>.counts) and from this Mac's right
# after the load; any difference stops the move. The query text is kept (<db>.counts.sql) so both sides run the same.
count_sql_my(){ awk 'NF{printf "%sselect \x27%s\x27, count(*) from openmrs.`%s`", (n++ ? " union all " : ""), $1, $1} END{print ";"}'; }
count_sql_pg(){ awk 'NF{printf "%sselect \x27%s\x27, count(*) from %s", (n++ ? " union all " : ""), $1, $1} END{print ";"}'; }
move_counts_differ(){ # EXPECTED_FILE < GOT : the tables whose count differs, as "table old->new"; nothing when all match
  awk -F'[\t|]' 'NR==FNR{got[$1]=$2; next} NF && (!($1 in got) || got[$1] != $2) {printf "%s %s->%s; ", $1, $2, ($1 in got ? got[$1] : "missing")}' - "$1" | cut -c1-600
}

if ! has_openmrs && [ ! -s "${MOVE_DIR}/openmrs.sql.gz" ]; then
  if ct volume exists "$OLD_MY_VOL" 2>/dev/null; then
    mkdir -p "$MOVE_DIR"; move_cleanup
    ct run -d -q --name "$MOVE_MY" -v "${OLD_MY_VOL}:/var/lib/mysql" "${MYSQL_IMAGE}" >/dev/null || fail "could not start ${MYSQL_IMAGE} on the old volume ${OLD_MY_VOL}"
    info "waiting up to 10 min for the old MySQL data (${OLD_MY_VOL}) to open (it may first recover from an unclean stop)"
    up=0; for i in $(seq 1 120); do [ "$(ct exec -e MYSQL_PWD="${MYSQL_ROOT_PASSWORD}" "$MOVE_MY" mysql -uroot -N -e 'select 1' 2>/dev/null)" = 1 ] && { up=1; break; }; sleep 5; done
    [ "$up" = 1 ] || { ct logs --tail 15 "$MOVE_MY" 2>&1 | sed 's/^/    /'; move_cleanup; fail "the old MySQL volume ${OLD_MY_VOL} did not open with MYSQL_ROOT_PASSWORD (${MYSQL_IMAGE}); its log is above"; }
    info "dumping openmrs from ${OLD_MY_VOL} (several minutes)"
    if ! ct exec -e MYSQL_PWD="${MYSQL_ROOT_PASSWORD}" "$MOVE_MY" mysqldump -uroot --single-transaction --quick --routines --triggers --events --hex-blob --set-gtid-purged=OFF --no-tablespaces openmrs \
      | gzip > "${MOVE_DIR}/openmrs.sql.gz.part"; then
      rm -f "${MOVE_DIR:?}/openmrs.sql.gz.part"; move_cleanup; fail "could not dump openmrs from ${OLD_MY_VOL}"
    fi
    ct exec -e MYSQL_PWD="${MYSQL_ROOT_PASSWORD}" "$MOVE_MY" mysql -uroot -N -B -e "select table_name from information_schema.tables where table_schema='openmrs' and table_type='BASE TABLE' order by 1" \
      | count_sql_my > "${MOVE_DIR}/openmrs.counts.sql" \
      && ct exec -i -e MYSQL_PWD="${MYSQL_ROOT_PASSWORD}" "$MOVE_MY" mysql -uroot -N -B < "${MOVE_DIR}/openmrs.counts.sql" > "${MOVE_DIR}/openmrs.counts" \
      || { rm -f "${MOVE_DIR:?}/openmrs.sql.gz.part"; move_cleanup; fail "could not count the rows of openmrs in ${OLD_MY_VOL}"; }
    mv "${MOVE_DIR}/openmrs.sql.gz.part" "${MOVE_DIR}/openmrs.sql.gz"
    move_cleanup
    stamp_put SOURCE_OFFSETS_RESET pending
    ok "openmrs dumped from the old volume ${OLD_MY_VOL} (the volume is kept)"
  elif [ "$installed_before" = 1 ]; then
    fail "this clinic was installed before, but this Mac's MySQL has no openmrs and there is no volume ${OLD_MY_VOL} to copy it from. Name the volume that holds it (OLD_MYSQL_VOLUME=<name>, see podman volume ls) and rerun --from 050; a seed would replace this clinic's own data"
  fi
fi
if [ -s "${MOVE_DIR}/openmrs.sql.gz" ]; then D="$MOVE_DIR"; rm -f "${CLINIC_DIR:?}/.openmrs-restore.done"; fi

pg_to_move=""; for db in odoo openelis; do pg_loaded "$db" || [ -s "${MOVE_DIR}/${db}.sql.gz" ] || pg_to_move="${pg_to_move} ${db}"; done
if [ -n "$pg_to_move" ]; then
  if ct volume exists "$OLD_PG_VOL" 2>/dev/null; then
    mkdir -p "$MOVE_DIR"; move_cleanup
    ct run -d -q --name "$MOVE_PG" -e POSTGRES_PASSWORD=unused -v "${OLD_PG_VOL}:/var/lib/postgresql/data" "${POSTGRES_IMAGE}" -c wal_level=logical >/dev/null || fail "could not start ${POSTGRES_IMAGE} on the old volume ${OLD_PG_VOL}"
    info "waiting up to 5 min for the old Postgres data (${OLD_PG_VOL}) to open"
    up=0; for i in $(seq 1 60); do ct exec "$MOVE_PG" pg_isready -U postgres >/dev/null 2>&1 && { up=1; break; }; sleep 5; done
    [ "$up" = 1 ] || { ct logs --tail 15 "$MOVE_PG" 2>&1 | sed 's/^/    /'; move_cleanup; fail "the old Postgres volume ${OLD_PG_VOL} did not open (${POSTGRES_IMAGE}); its log is above"; }
    ct exec "$MOVE_PG" pg_dumpall -U postgres --roles-only | { grep -vE '^(CREATE|ALTER) ROLE postgres[ ;]' || true; } > "${MOVE_DIR}/roles.sql" \
      || { move_cleanup; fail "could not read the roles from ${OLD_PG_VOL}"; }
    for db in $pg_to_move; do
      info "dumping ${db} from ${OLD_PG_VOL}"
      if ! ct exec "$MOVE_PG" pg_dump -U postgres -d "$db" | gzip > "${MOVE_DIR}/${db}.sql.gz.part"; then
        rm -f "${MOVE_DIR:?}/${db:?}.sql.gz.part"; move_cleanup; fail "could not dump ${db} from ${OLD_PG_VOL}"
      fi
      ct exec "$MOVE_PG" psql -U postgres -d "$db" -At -c "select format('%I.%I', schemaname, tablename) from pg_tables where schemaname not in ('pg_catalog','information_schema') order by 1" \
        | count_sql_pg > "${MOVE_DIR}/${db}.counts.sql" \
        && ct exec -i "$MOVE_PG" psql -U postgres -d "$db" -At -v ON_ERROR_STOP=1 < "${MOVE_DIR}/${db}.counts.sql" > "${MOVE_DIR}/${db}.counts" \
        || { rm -f "${MOVE_DIR:?}/${db:?}.sql.gz.part"; move_cleanup; fail "could not count the rows of ${db} in ${OLD_PG_VOL}"; }
      mv "${MOVE_DIR}/${db}.sql.gz.part" "${MOVE_DIR}/${db}.sql.gz"
    done
    move_cleanup
    stamp_put SOURCE_OFFSETS_RESET pending
    ok "${pg_to_move# } dumped from the old volume ${OLD_PG_VOL} (the volume is kept)"
  elif [ "$installed_before" = 1 ]; then
    fail "this clinic was installed before, but this Mac's Postgres lacks${pg_to_move} and there is no volume ${OLD_PG_VOL} to copy it from. Name the volume that holds it (OLD_POSTGRES_VOLUME=<name>, see podman volume ls) and rerun --from 050; the baseline images would replace this clinic's own data"
  fi
fi
# The old cluster's roles, with their password hashes, come first: the dumps are owned by them and grant to them.
if [ -s "${MOVE_DIR}/roles.sql" ]; then pg_su -q -d postgres -f "${MOVE_DIR}/roles.sql" >/dev/null 2>&1 || true; ok "roles copied from the old Postgres"; fi

# move:end

DONE="${CLINIC_DIR}/.openmrs-restore.done"
has_person=0; has_openmrs && has_person=1
has_done=0; [ -f "$DONE" ] && has_done=1
# No openmrs dump in the seed: an openmrs already here is this node's own data, kept as it is.
if [ "$has_person" = 1 ] && [ "$has_done" = 0 ] && [ ! -f "${D}/openmrs.sql.gz" ]; then
  date -u +%Y-%m-%dT%H:%M:%SZ > "$DONE"; has_done=1
  ok "openmrs kept as it is: the seed has no openmrs.sql.gz"
fi
db_tables=0
dump_tables=0
if [ "$has_person" = 1 ] && [ "$has_done" = 0 ]; then
  info "openmrs exists with no completion marker; counting the dump's tables to tell a finished restore from an interrupted one (a minute or two)"
  db_tables="$(printf 'select count(*) from information_schema.tables where table_schema="openmrs" and table_type="BASE TABLE"' | mysql_root)"
  dump_tables="$(gunzip -c "${D}/openmrs.sql.gz" | grep -c '^CREATE TABLE ' || true)"
fi

case "$(restore_state "$has_person" "$has_done" "$db_tables" "$dump_tables")" in
  skip) skip "openmrs schema already restored" ;;
  adopt) date -u +%Y-%m-%dT%H:%M:%SZ > "$DONE"; skip "openmrs schema already restored (${db_tables} of ${dump_tables} tables; marker written)" ;;
  interrupted)
    fail "openmrs holds ${db_tables} of the dump's ${dump_tables} tables and has no completion marker: an earlier restore was interrupted. A half-restored database is not dropped automatically. If this node holds nothing you need, drop it yourself and resume: $(mysql_bin mysql) --socket=${MYSQL_SOCK} -uroot -p -e 'drop database openmrs'  then --from 050" ;;
  restore)
    [ -f "${D}/openmrs.sql.gz" ] || fail "openmrs is not on this Mac and there is no seed to load it from: run again with --seed <folder holding openmrs.sql.gz>"
    mem_mb="$(node_mem_mb)"
    pool_mb="$(restore_pool_mb "$mem_mb")"
    before="$(printf 'select concat_ws(" ", @@innodb_buffer_pool_size, @@innodb_redo_log_capacity, @@innodb_flush_log_at_trx_commit, @@sync_binlog)' | mysql_root)"

    # shellcheck disable=SC2086
    revert(){ [ -n "${before:-}" ] && restore_revert_sql $before | mysql_root >/dev/null 2>&1 || true; [ -n "${hb:-}" ] && kill "$hb" 2>/dev/null || true; }
    trap revert EXIT
    restore_tune_sql "$pool_mb" | mysql_root >/dev/null && info "restore settings: buffer pool ${pool_mb} MB (server sees ${mem_mb} MB), redo log 2 GB, relaxed flush -- SET GLOBAL only, put back when the restore ends" \
      || info "could not raise the restore settings; restoring on the server's own"
    n_def="$(gunzip -c "${D}/openmrs.sql.gz" | definer_sql | tee "${CLINIC_DIR}/.openmrs-definers.sql" | grep -c 'CREATE USER' || true)"
    if [ "${n_def:-0}" -gt 0 ]; then
      { printf 'SET sql_log_bin=0;\n'; cat "${CLINIC_DIR}/.openmrs-definers.sql"; } | mysql_root
      ok "definer accounts the dump names: ${n_def} (locked; they own its triggers and views)"
    fi

    rm -f "${CLINIC_DIR}/.openmrs-definers.sql"
    info "restoring openmrs (this is the slow one: 10 min on an SSD laptop, an hour or more on a small cloud disk)"
    ( while sleep 300; do
        mb="$(printf 'select round(sum(data_length+index_length)/1048576) from information_schema.tables where table_schema="openmrs"' | mysql_root 2>/dev/null || true)"
        printf '  still restoring openmrs: %s MB loaded (%s)\n' "${mb:-?}" "$(date -u +%H:%M:%SZ)"
      done ) &
    hb=$!
    ( printf 'SET sql_log_bin=0;\nCREATE DATABASE IF NOT EXISTS openmrs;\nUSE openmrs;\n'; gunzip -c "${D}/openmrs.sql.gz" ) | my_root
    revert; trap - EXIT; hb=""
    date -u +%Y-%m-%dT%H:%M:%SZ > "$DONE"
    ;;
esac

# The restore's put-back is best effort and MySQL refuses a resize while another is running: settle on the standing size here.
for _ in $(seq 30); do
  [ "$(( $(pool_now) / 1048576 ))" = "$want_mb" ] && break
  my_root -e "SET GLOBAL innodb_buffer_pool_size = ${want_mb} * 1048576" 2>/dev/null || true
  sleep 2
done
got_mb="$(( $(pool_now) / 1048576 ))"
[ "$got_mb" = "$want_mb" ] && ok "mysql buffer pool back at ${want_mb} MB" \
  || fail "mysql buffer pool is ${got_mb} MB, config/mysql/sync-tuning.cnf says ${want_mb} MB: rerun --only 050"

persons="$(printf 'select count(*) from openmrs.person' | mysql_root)"
obs="$(printf 'select count(*) from openmrs.obs' | mysql_root)"
[ "${persons:-0}" -gt 0 ] && ok "openmrs restored: person=${persons} obs=${obs}" || fail "openmrs.person is empty after restore"
if [ -s "${MOVE_DIR}/openmrs.counts" ]; then
  bad="$(my_root -N -B < "${MOVE_DIR}/openmrs.counts.sql" | move_counts_differ "${MOVE_DIR}/openmrs.counts")"
  [ -z "$bad" ] || fail "openmrs on this Mac does not match ${OLD_MY_VOL}: ${bad} The volume is untouched; call the operator before going further"
  ok "openmrs matches ${OLD_MY_VOL}: every one of its $(grep -c . "${MOVE_DIR}/openmrs.counts") tables has the same row count"
fi

# seed-floors:begin
max_id(){ printf 'select ifnull(max(`%s`), 0) from openmrs.`%s`' "$2" "$1" | mysql_root 2>/dev/null | tail -1; }
v="$(record_seed_floors "${REPO_DIR}/sync/tables/openmrs.conf" max_id)" || fail "$v"
while IFS= read -r l; do if [ -n "$l" ]; then ok "${l#ok }"; fi; done <<EOF
$v
EOF

# seed-floors:end

printf 'SET sql_log_bin=0; ALTER TABLE openmrs.liquibasechangelog MODIFY ID VARCHAR(255) NOT NULL;\n' | mysql_root
[ "$(printf 'select character_maximum_length from information_schema.columns where table_schema="openmrs" and table_name="liquibasechangelog" and column_name="ID"' | mysql_root)" = 255 ] \
  && ok "openmrs liquibasechangelog.ID is varchar(255)" || fail "could not widen openmrs.liquibasechangelog.ID"

# sink-grants:begin
grants="$(sink_grant_sql)" || fail "could not build the sink user's grants from sync/tables/openmrs.conf [down]"
mysql_root <<SQL
CREATE USER IF NOT EXISTS '${OPENMRS_DB_USERNAME}'@'%' IDENTIFIED BY '${OPENMRS_DB_PASSWORD}';
ALTER USER '${OPENMRS_DB_USERNAME}'@'%' IDENTIFIED BY '${OPENMRS_DB_PASSWORD}';
GRANT ALL ON openmrs.* TO '${OPENMRS_DB_USERNAME}'@'%';
CREATE USER IF NOT EXISTS 'debezium'@'%' IDENTIFIED BY '${DEBEZIUM_PASSWORD}';
GRANT SELECT, RELOAD, SHOW DATABASES, REPLICATION SLAVE, REPLICATION CLIENT ON *.* TO 'debezium'@'%';
CREATE USER IF NOT EXISTS 'sink'@'%' IDENTIFIED BY '${OPENMRS_SINK_PASSWORD}';
GRANT SYSTEM_VARIABLES_ADMIN ON *.* TO 'sink'@'%';
${grants}
FLUSH PRIVILEGES;
SQL
[ "$(printf "select count(*) from mysql.user where user in ('%s','debezium','sink')" "${OPENMRS_DB_USERNAME}" | mysql_root)" = 3 ] && ok "mysql users ${OPENMRS_DB_USERNAME}, debezium, sink" || fail "mysql users not created"
missing="$(printf '%s\n' "${SINK_GRANTS_READ_SQL}" | mysql_root | sink_grants_missing)" || fail "could not read back the sink user's grants"
[ -z "$missing" ] && ok "sink user granted on every down table: $(down_tables | tr '\n' ' ')" \
  || fail "the sink user lacks SELECT, INSERT, UPDATE or DELETE on: $(printf '%s' "$missing" | tr '\n' ' ')"

# sink-grants:end
# signal-table:begin
printf '%s;\n%s;\nFLUSH PRIVILEGES;\n' "$(signal_table_ddl)" "$(signal_table_grant)" | mysql_root >/dev/null || fail "could not create $(signal_table_db).debezium_signal or grant the debezium user on it"
# An older install made data a text column: set it to varchar(2048).
if [ "$(printf "select data_type from information_schema.columns where table_schema='%s' and table_name='debezium_signal' and column_name='data'" "$(signal_table_db)" | mysql_root)" = text ]; then
  printf 'SET sql_log_bin=0; ALTER TABLE %s.debezium_signal MODIFY data VARCHAR(2048) NULL;\n' "$(signal_table_db)" | mysql_root >/dev/null \
    || fail "could not change $(signal_table_db).debezium_signal.data to varchar(2048) (a signal longer than 2048 characters?)"
  ok "$(signal_table_db).debezium_signal.data changed from text to varchar(2048)"
fi
v="$(signal_table_read_sql | mysql_root | signal_table_verdict)" || fail "$v"
ok "${v#ok }"

# signal-table:end

# Bahmni Connect (bahmniOfflineSync) is not in the clinic image: drop its scheduler task and settings.
printf 'SET sql_log_bin=0;
DELETE FROM openmrs.scheduler_task_config_property WHERE task_config_id IN (SELECT task_config_id FROM openmrs.scheduler_task_config WHERE schedulable_class LIKE "org.bahmni.module.bahmniOfflineSync.%%");
DELETE FROM openmrs.scheduler_task_config WHERE schedulable_class LIKE "org.bahmni.module.bahmniOfflineSync.%%";
DELETE FROM openmrs.global_property WHERE property LIKE "bahmniOfflineSync.%%";
' | mysql_root >/dev/null || fail "could not remove Bahmni Connect's scheduler task and settings from openmrs"
left="$(printf 'select (select count(*) from openmrs.scheduler_task_config where schedulable_class like "org.bahmni.module.bahmniOfflineSync.%%") + (select count(*) from openmrs.global_property where property like "bahmniOfflineSync.%%")' | mysql_root)"
[ "$left" = 0 ] && ok "no Bahmni Connect (bahmniOfflineSync) task or setting in openmrs" || fail "${left} Bahmni Connect row(s) still in openmrs"

# Feed events whose drug or concept no longer exists (and Bahmni Connect's): readers retry them forever.
STALE_WHERE='category = "offline-concepts" OR (object LIKE "/openmrs/ws/rest/v1/reference-data/drug/%%" AND NOT EXISTS (SELECT 1 FROM openmrs.drug d WHERE d.uuid = substring_index(substring_index(e.object, "?", 1), "/", -1))) OR (object LIKE "/openmrs/ws/rest/v1/reference-data/%%" AND object NOT LIKE "/openmrs/ws/rest/v1/reference-data/drug/%%" AND NOT EXISTS (SELECT 1 FROM openmrs.concept c WHERE c.uuid = substring_index(substring_index(e.object, "?", 1), "/", -1)))'
stale="$(printf "SELECT substring_index(substring_index(object, '?', 1), '/', -1) FROM openmrs.event_records e WHERE ${STALE_WHERE}" | mysql_root)" || fail "could not read openmrs.event_records"
# The list is kept in STALE_FILE until the Odoo and OpenELIS readers' failed retries of them are removed below.
STALE_FILE="${CLINIC_DIR}/.stale-feed-events"
if [ -n "$stale" ]; then
  printf '%s\n' "$stale" >> "$STALE_FILE"
  printf "USE openmrs; SET sql_log_bin=0; DELETE e FROM event_records e WHERE ${STALE_WHERE};\n" | mysql_root >/dev/null || fail "could not remove stale events from openmrs.event_records"
  ok "removed $(printf '%s\n' "$stale" | wc -l | tr -d ' ') feed event(s) for drugs or concepts no longer in openmrs"
else
  skip "no stale feed events in openmrs.event_records"
fi

psql_pg <<SQL
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='odoo')     THEN CREATE ROLE odoo     SUPERUSER LOGIN REPLICATION PASSWORD '${ODOO_DB_PASSWORD}'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='clinlims') THEN CREATE ROLE clinlims LOGIN REPLICATION PASSWORD '${OPENELIS_DB_PASSWORD}'; END IF;
  -- The seed dumps carry GRANTs to these sink roles, so they must exist BEFORE the
  -- restore (bare here; the sink-role scripts below set passwords + table grants).
  -- poc_sink appears in the OpenELIS dump but the fleet has no script for it -- a
  -- bare role satisfies the grant. (first live clinic, manpur)
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='odoo_sink')     THEN CREATE ROLE odoo_sink     LOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='clinlims_sink') THEN CREATE ROLE clinlims_sink LOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='poc_sink')      THEN CREATE ROLE poc_sink      LOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='atomfeed-console') THEN CREATE ROLE "atomfeed-console"; END IF;
END \$\$;
ALTER ROLE odoo WITH PASSWORD '${ODOO_DB_PASSWORD}';
ALTER ROLE clinlims WITH PASSWORD '${OPENELIS_DB_PASSWORD}';
SQL
# Odoo and OpenELIS load from the SQL dumps inside their baseline images. The OpenELIS one is a
# Postgres 9.6 dump: system_user, reserved since Postgres 16, is quoted everywhere but in the COPY data.
ODOO_IMAGE="$(pin_get BASELINE_ODOO_IMAGE)"; ELIS_IMAGE="$(pin_get BASELINE_OPENELIS_IMAGE)"
[ -n "${ODOO_IMAGE}" ] && [ -n "${ELIS_IMAGE}" ] || fail "BASELINE_ODOO_IMAGE and BASELINE_OPENELIS_IMAGE must be set in ${VERSIONS_FILE}"
pg_image(){ case "$1" in odoo) printf '%s' "${ODOO_IMAGE}" ;; openelis) printf '%s' "${ELIS_IMAGE}" ;; esac; }
pg_source_name(){ [ ! -s "${MOVE_DIR}/$1.sql.gz" ] || { printf '%s (from %s)' "${MOVE_DIR}/$1.sql.gz" "${OLD_PG_VOL}"; return; }; case "$1" in odoo) printf '%s:/docker-entrypoint-initdb.d/odoodb_backup.sql.gz' "${ODOO_IMAGE}" ;; openelis) printf '%s:/resources/openelis_backup.sql' "${ELIS_IMAGE}" ;; esac; }
pg_source(){ # DB -> its dump on stdout
  [ ! -s "${MOVE_DIR}/$1.sql.gz" ] || { gunzip -c "${MOVE_DIR}/$1.sql.gz"; return; }
  case "$1" in
    odoo) ct run --rm --entrypoint gunzip "${ODOO_IMAGE}" -c /docker-entrypoint-initdb.d/odoodb_backup.sql.gz 2>/dev/null ;;
    openelis) ct run --rm --entrypoint cat "${ELIS_IMAGE}" /resources/openelis_backup.sql 2>/dev/null \
                | perl -pe 'if ($c) { $c = 0 if /^\\\.$/; next } s/(?<![\w"])system_user(?![\w"])/"system_user"/g; $c = 1 if /^COPY .* FROM stdin;$/' ;;
  esac
}
# Odoo, odoo-connect and OpenELIS, when running, are stopped while a database of theirs is loaded, and started
# again once this task is done with Postgres: a running Odoo keeps serving the asset bundles it cached, which
# then answer 404. A rerun with both databases present leaves them running.
pg_to_load=""; for db in odoo openelis; do pg_loaded "$db" || pg_to_load="${pg_to_load} ${db}"; done
pg_apps_stopped=""
if [ -n "$pg_to_load" ]; then
  for c in odoo odoo-connect openelis; do
    c="${COMPOSE_PROJECT_NAME}-${c}-1"
    [ "$(ct inspect --format '{{.State.Running}}' "$c" 2>/dev/null || printf false)" = true ] || continue
    ensure_stopped "$c" && ok "${c} stopped while its database is loaded" || fail "${c} will not stop: ${COMPOSE_CMD} ps"
    pg_apps_stopped="${pg_apps_stopped} ${c}"
  done
fi
for db in odoo openelis; do
  if pg_loaded "$db"; then skip "database $db exists"; else
    [ -s "${MOVE_DIR}/${db}.sql.gz" ] || ct image exists "$(pg_image "$db")" || ct pull -q "$(pg_image "$db")" >/dev/null || fail "could not pull $(pg_image "$db")"
    # An empty database left by an earlier failed load is dropped and loaded again.
    printf 'DROP DATABASE IF EXISTS %s WITH (FORCE)\n' "$db" | pg_su -q
    printf 'CREATE DATABASE %s OWNER odoo\n' "$db" | pg_su -q
    [ "$db" = openelis ] && printf 'CREATE EXTENSION IF NOT EXISTS "uuid-ossp";\n' | pg_su -d openelis -q
    if ! out="$(pg_source "$db" | pg_su -d "$db" -q -1 -v ON_ERROR_STOP=1 2>&1 >/dev/null)"; then
      printf 'DROP DATABASE IF EXISTS %s WITH (FORCE)\n' "$db" | pg_su -q
      fail "could not load $(pg_source_name "$db") (nothing kept): $(printf '%s' "$out" | grep -m1 -E 'ERROR|invalid|restrict' || printf '%s' "$out" | tail -1)"
    fi
    pg_loaded "$db" || fail "$(pg_source_name "$db") loaded but $db has no application tables: is it an ${db} dump?"
    ok "database $db loaded from $(pg_source_name "$db")"
    if [ -s "${MOVE_DIR}/${db}.counts" ]; then
      bad="$(pg_su -d "$db" -At < "${MOVE_DIR}/${db}.counts.sql" | move_counts_differ "${MOVE_DIR}/${db}.counts")"
      if [ -n "$bad" ]; then
        printf 'DROP DATABASE IF EXISTS %s WITH (FORCE)\n' "$db" | pg_su -q
        fail "${db} on this Mac does not match ${OLD_PG_VOL} (dropped again; the volume is untouched): ${bad} Call the operator before going further"
      fi
      ok "${db} matches ${OLD_PG_VOL}: every one of its $(grep -c . "${MOVE_DIR}/${db}.counts") tables has the same row count"
    fi
    if [ "$db" = odoo ]; then
      # odoo-assets:begin
      n="$(printf '%s\n' "delete from ir_attachment where res_model='ir.ui.view' and name like '%assets%'" | pg_su -d odoo -At 2>/dev/null | sed -nE 's/^DELETE ([0-9]+)$/\1/p')"
      [ -n "$n" ] || fail "could not drop the seed's Odoo asset-bundle rows"
      ok "odoo: dropped ${n} asset-bundle attachment row(s) from the seed; Odoo rebuilds them on first request"
      # odoo-assets:end
    fi
  fi
done

if [ -s "$STALE_FILE" ]; then
  for db in odoo:public openelis:clinlims; do
    sort -u "$STALE_FILE" | while read -r u; do
      [ -n "$u" ] || continue
      printf "DELETE FROM %s.failed_events WHERE event_content LIKE '%%/%s%%'; DELETE FROM %s.failed_event_retry_log WHERE event_content LIKE '%%/%s%%';\n" "${db#*:}" "$u" "${db#*:}" "$u"
    done | pg_su -d "${db%%:*}" -q -v ON_ERROR_STOP=1 >/dev/null || fail "could not remove the ${db%%:*} feed reader's failed events for stale openmrs events"
  done
  ok "removed the Odoo and OpenELIS readers' failed retries of $(sort -u "$STALE_FILE" | grep -c .) stale openmrs feed event(s)"
  rm -f "$STALE_FILE"
fi

for c in ${pg_apps_stopped}; do ct start "$c" >/dev/null && ok "${c} started again" || fail "${c} would not start again: ${COMPOSE_CMD} logs ${c}"; done

# A running Odoo whose cached asset bundle no longer answers (its rows were dropped while it ran) is restarted once,
# so it builds them again. An Odoo that is not running builds them when it starts.
ODC="${COMPOSE_PROJECT_NAME}-odoo-1"
odoo_wait(){ local i; for i in $(seq 1 12); do [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://localhost:8069/web/login" 2>/dev/null)" = 200 ] && return 0; sleep 10; done; return 1; }
odoo_css_code(){
  local path; path="$(curl -s --max-time 10 "http://localhost:8069/web/login" 2>/dev/null | grep -oE 'href="[^"]*assets_frontend[^"]*\.css"' | head -1 | sed -E 's/href="([^"]*)"/\1/' || true)"
  [ -n "$path" ] && curl -s -o /dev/null -w '%{http_code}' --max-time 30 "http://localhost:8069${path}" 2>/dev/null || printf none
}
if [ "$(ct inspect --format '{{.State.Running}}' "$ODC" 2>/dev/null || printf false)" = true ]; then
  info "waiting up to 2 min for Odoo to answer"
  odoo_wait || fail "Odoo is running but not answering on :8069: ${COMPOSE_CMD} logs odoo"
  code="$(odoo_css_code)"
  if [ "$code" = 200 ]; then ok "Odoo's stylesheet answers"
  else
    info "Odoo's stylesheet answers ${code}: it holds a bundle whose rows are gone; restarting it once to rebuild"
    ct restart "$ODC" >/dev/null || fail "could not restart ${ODC}"
    info "waiting up to 2 min for Odoo to answer again"
    odoo_wait || fail "Odoo did not answer after its restart: ${COMPOSE_CMD} logs odoo"
    code="$(odoo_css_code)"
    [ "$code" = 200 ] && ok "Odoo's stylesheet answers after a rebuild" || fail "Odoo's stylesheet still answers ${code} after a restart: ${COMPOSE_CMD} logs odoo | grep -i asset"
  fi
fi
bash scripts/create-odoo-sink-role.sh
bash scripts/create-clinlims-sink-role.sh

partners="$(printf 'select count(*) from res_partner' | pg_su -d odoo -At)"
[ "${partners:-0}" -gt 0 ] && ok "odoo restored: res_partner=${partners}" || fail "res_partner is empty after restore"

sync_publication(){ # db  subsystems-prefix  pg-schema  pubname
  local db="$1" prefix="$2" schema="$3" pub="$4" tables t parts=""
  tables="$(subsystem_tables "${prefix}")"
  [ -n "${tables}" ] || fail "no ${prefix} tables in the [up] section of ${REPO_DIR}/sync/tables/ (odoo.conf or openelis.conf)"
  for t in ${tables}; do parts="${parts}${parts:+, }${schema}.${t}"; done
  pg_su -d "${db}" -v ON_ERROR_STOP=1 -q <<SQL
DO \$\$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = '${pub}') THEN
    EXECUTE 'ALTER PUBLICATION ${pub} SET TABLE ${parts}';
  ELSE
    EXECUTE 'CREATE PUBLICATION ${pub} FOR TABLE ${parts}';
  END IF;
END \$\$;
SQL
}

sync_publication odoo odoo public dbz_odoo_owned
sync_publication openelis clinlims clinlims dbz_clinlims_owned

want_odoo="$(subsystem_tables odoo | wc -l | tr -d ' ')"
want_clinlims="$(subsystem_tables clinlims | wc -l | tr -d ' ')"
got_odoo="$(printf "select count(*) from pg_publication_tables where pubname='dbz_odoo_owned'" | pg_su -d odoo -At)"
got_clinlims="$(printf "select count(*) from pg_publication_tables where pubname='dbz_clinlims_owned'" | pg_su -d openelis -At)"
[ "${got_odoo:-0}" = "${want_odoo}" ] && ok "publication dbz_odoo_owned: ${got_odoo} tables" || fail "publication dbz_odoo_owned: ${got_odoo:-0} tables, want ${want_odoo}"
[ "${got_clinlims:-0}" = "${want_clinlims}" ] && ok "publication dbz_clinlims_owned: ${got_clinlims} tables" || fail "publication dbz_clinlims_owned: ${got_clinlims:-0} tables, want ${want_clinlims}"

# The Postgres source connectors' own roles: replication, and read on their publication's tables only.
source_role(){ # db  schema  pubname  role  password
  pg_su -d "$1" -v ON_ERROR_STOP=1 -q <<SQL
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='$4') THEN CREATE ROLE $4 LOGIN REPLICATION; END IF;
END \$\$;
ALTER ROLE $4 WITH LOGIN REPLICATION NOSUPERUSER PASSWORD '$5';
GRANT CONNECT ON DATABASE $1 TO $4;
GRANT USAGE ON SCHEMA $2 TO $4;
SELECT format('GRANT SELECT ON %I.%I TO $4', schemaname, tablename) FROM pg_publication_tables WHERE pubname = '$3' \\gexec
SQL
  [ "$(printf "select count(*) from pg_publication_tables where pubname='%s' and not has_table_privilege('%s', format('%%I.%%I', schemaname, tablename), 'SELECT')" "$3" "$4" | pg_su -d "$1" -At)" = 0 ] \
    && ok "role $4: replication, read on every ${3} table" || fail "role $4 cannot read every ${3} table"
}
source_role odoo public dbz_odoo_owned odoo_source "${ODOO_SOURCE_PASSWORD}"
source_role openelis clinlims dbz_clinlims_owned clinlims_source "${CLINLIMS_SOURCE_PASSWORD}"

# The copies from the old volumes are loaded and checked. Their dumps go to the backup folder, off the podman
# machine's disk, and are never pruned; the first backup of this Mac's servers follows at once.
if [ -d "$MOVE_DIR" ]; then
  bk="$(db_secret BACKUP_DIR)"; bk="${bk:-${HOME}/bahmni-backups}"
  kept="${bk}/move-$(date +%Y-%m-%d_%H%M)"
  mkdir -p "$bk" && chmod 700 "$bk" && mv "$MOVE_DIR" "$kept" || fail "could not keep the dumps of the old volumes in ${kept}"
  ok "dumps of the old volumes kept in ${kept} (${OLD_MY_VOL} and ${OLD_PG_VOL} are kept too: podman volume rm once this clinic is checked)"
  info "taking the first backup of this Mac's databases (a minute or more)"
  out="$("${CLINIC_DIR}/scripts/backup-databases.sh" --now 2>&1)" || fail "the first backup after the move failed: $(printf '%s' "$out" | tail -1)"
  ok "first backup: $(printf '%s' "$out" | tail -1 | sed 's/^.*backup: //')"
fi
