#!/usr/bin/env bash
# The clinic's MySQL and Postgres on the Mac itself: Homebrew formulas (sync/versions.env), data under clinic/db,
# one LaunchDaemon each (started at boot without a login, run as the clinic's user, restarted when they exit),
# and LaunchDaemon com.bahmni.backup, which runs scripts/backup-databases.sh (restic) at boot and hourly.
# Sourced by host-macos.sh; needs lib.sh.

HOSTDB_PG_WRAPPER="${CLINIC_DIR}/host-db/postgres.sh"
HOSTDB_KEEP_SERVICES=" bahmni-mysql bahmni-postgres kafka kafka-connect mirrormaker-connect "   # stopped last, after the sources drain

hostdb_plist(){ # LABEL LOGNAME ARG... : in the same layout every time, so an installed copy compares equal.
  # HOSTDB_PLIST_HOURLY=1 runs it at load and every hour instead of keeping it alive.
  local label="$1" logname="$2" u g a home=''; shift 2
  u="$(id -un)"; g="$(id -gn)"
  [ "${HOSTDB_PLIST_HOURLY:-0}" != 1 ] || home="$(printf '\t\t<key>HOME</key>\n\t\t<string>%s</string>\n' "${HOME}")"
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>EnvironmentVariables</key>
	<dict>
${home:+${home}
}		<key>LC_ALL</key>
		<string>en_US.UTF-8</string>
	</dict>
	<key>ExitTimeOut</key>
	<integer>300</integer>
	<key>GroupName</key>
	<string>${g}</string>
EOF
  if [ "${HOSTDB_PLIST_HOURLY:-0}" = 1 ]; then   # the clinic's own work goes first
    printf '\t<key>LowPriorityIO</key>\n\t<true/>\n\t<key>Nice</key>\n\t<integer>10</integer>\n\t<key>StartInterval</key>\n\t<integer>3600</integer>\n'
  else printf '\t<key>KeepAlive</key>\n\t<true/>\n'; fi
  cat <<EOF
	<key>Label</key>
	<string>${label}</string>
	<key>ProgramArguments</key>
	<array>
EOF
  for a in "$@"; do printf '\t\t<string>%s</string>\n' "$a"; done
  cat <<EOF
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>${HOME}/Library/Logs/${logname}.err</string>
	<key>StandardOutPath</key>
	<string>${HOME}/Library/Logs/${logname}.out</string>
	<key>UserName</key>
	<string>${u}</string>
</dict>
</plist>
EOF
}

hostdb_mysql_plist(){ hostdb_plist "${MYSQL_DAEMON_LABEL}" bahmni-mysql "$(mysql_bin mysqld)" "--defaults-file=${MYSQL_CNF}"; }
hostdb_pg_plist(){ hostdb_plist "${POSTGRES_DAEMON_LABEL}" bahmni-postgres /bin/bash "${HOSTDB_PG_WRAPPER}" "$(pg_bin postgres)" "${PG_DATADIR}"; }
hostdb_backup_plist(){ HOSTDB_PLIST_HOURLY=1 hostdb_plist "${BACKUP_DAEMON_LABEL}" bahmni-backup /bin/bash "${CLINIC_DIR}/scripts/backup-databases.sh"; }
hostdb_daemon_plist(){ # LABEL
  case "$1" in
    "${MYSQL_DAEMON_LABEL}") hostdb_mysql_plist ;;
    "${POSTGRES_DAEMON_LABEL}") hostdb_pg_plist ;;
    *) hostdb_backup_plist ;;
  esac
}
hostdb_plist_path(){ printf '/Library/LaunchDaemons/%s.plist' "$1"; }

hostdb_pending(){ # : the root steps the three daemons need, comma-separated; nothing when none
  local out='' label body f
  for label in "${MYSQL_DAEMON_LABEL}" "${POSTGRES_DAEMON_LABEL}" "${BACKUP_DAEMON_LABEL}"; do
    body="$(hostdb_daemon_plist "$label")"
    f="$(hostdb_plist_path "$label")"
    if [ "$body" != "$(cat "$f" 2>/dev/null)" ]; then out="${out:+${out}, }LaunchDaemon ${label}"
    elif ! launchctl print "system/${label}" >/dev/null 2>&1; then out="${out:+${out}, }LaunchDaemon ${label} load"; fi
  done
  printf '%s' "$out"
}

hostdb_mysql_cnf(){
  cat <<EOF
# rendered by the clinic installer (clinic/install/hostdb.sh)
[mysqld]
datadir = ${MYSQL_DATADIR}
socket = ${MYSQL_SOCK}
pid-file = ${MYSQL_PIDFILE}
log-error = ${DB_DIR}/mysqld.err
bind-address = 127.0.0.1
port = 3306
mysqlx = OFF
skip-name-resolve = ON
# APFS is case-insensitive: 2 is the only setting MySQL accepts there; it is fixed when the data directory is made.
lower_case_table_names = 2
character-set-server = utf8
collation-server = utf8_general_ci
sql-mode = NO_ENGINE_SUBSTITUTION
auto-increment-increment = 10
auto-increment-offset = ${BHS_SITE_NUMBER:?}
server-id = ${BHS_SITE_NUMBER:?}
wait-timeout = 604800
interactive-timeout = 604800
# Every commit reaches the disk (InnoDB and the binlog use F_FULLFSYNC on macOS).
innodb_flush_log_at_trx_commit = 1
sync_binlog = 1
!includedir ${CLINIC_DIR}/config/mysql

[client]
socket = ${MYSQL_SOCK}
EOF
}

hostdb_pg_conf(){
  cat <<EOF
# rendered by the clinic installer (clinic/install/hostdb.sh); included from postgresql.conf
listen_addresses = '127.0.0.1'
port = 5432
unix_socket_directories = '${PG_SOCK_DIR}'
unix_socket_permissions = 0700
wal_level = logical
max_replication_slots = 10
max_wal_senders = 10
# Every commit reaches the disk: on macOS only fsync_writethrough (F_FULLFSYNC) flushes the drive's cache.
fsync = on
synchronous_commit = on
full_page_writes = on
wal_sync_method = fsync_writethrough
EOF
}

hostdb_pg_hba(){
  cat <<'EOF'
# rendered by the clinic installer (clinic/install/hostdb.sh)
# The socket is trusted: its directory is 0700, so only the clinic's user reaches it.
local   all          all                  trust
host    all          all  127.0.0.1/32    scram-sha-256
host    all          all  ::1/128         scram-sha-256
host    replication  all  127.0.0.1/32    scram-sha-256
host    replication  all  ::1/128         scram-sha-256
EOF
}

hostdb_write(){ # FILE : stdin into FILE when it differs; returns 0 when it changed
  local f="$1" t; t="$(mktemp "${f}.XXXXXX")"; cat > "$t"
  if cmp -s "$t" "$f"; then rm -f "$t"; return 1; fi
  mv "$t" "$f"; return 0
}

hostdb_port_holder(){ lsof -nP -iTCP:"$1" -sTCP:LISTEN -Fc 2>/dev/null | sed -n 's/^c//p' | head -1 || true; }

hostdb_wait(){ # mysql|postgres SECONDS
  local i
  for i in $(seq 1 $(( $2 / 2 ))); do
    case "$1" in mysql) "$(mysql_bin mysqladmin)" --socket="${MYSQL_SOCK}" ping >/dev/null 2>&1 && return 0 ;; postgres) pg_ready && return 0 ;; esac
    sleep 2
  done
  return 1
}

hostdb_restart(){ # mysql|postgres : the daemon's process is the clinic user's; launchd starts it again when it exits
  local pid i
  case "$1" in
    mysql) pid="$(cat "${MYSQL_PIDFILE}" 2>/dev/null || true)"; [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true ;;
    postgres) pid="$(head -1 "${PG_DATADIR}/postmaster.pid" 2>/dev/null || true)"; [ -z "$pid" ] || kill -INT "$pid" 2>/dev/null || true ;;
  esac
  if [ -n "$pid" ]; then for i in $(seq 1 150); do kill -0 "$pid" 2>/dev/null || break; sleep 2; done; fi
  hostdb_wait "$1" 300
}

hostdb_old_stack(){ # -> "NAME SERVICE" for each container this install replaces: the old database containers, every
  # container that depends on them, directly or not (podman removes no container another depends on), and every
  # container of this clinic under another compose project (an older install named it bahmni-<slug>)
  local here c
  here="$(printf '%s' "${CLINIC_DIR}" | tr 'A-Z' 'a-z')"
  for c in $(ct ps -a --filter label=com.docker.compose.project --format '{{.Names}}' 2>/dev/null); do
    ct inspect --format "${c}"'|{{.ID}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}|{{.Dependencies}}' "$c" 2>/dev/null || true
  done | awk -F'|' -v here="$here" -v proj="${COMPOSE_PROJECT_NAME}" '
    tolower($5) == here {
      n++; name[n] = $1; id[n] = $2; svc[n] = $4; deps[n] = $6
      if ($4 == "bahmni-mysql" || $4 == "bahmni-postgres" || $3 != proj) sel[$2] = 1
    }
    END {
      do {
        added = 0
        for (i = 1; i <= n; i++) {
          if (id[i] in sel) continue
          for (s in sel) if (index(deps[i], s)) { hit = id[i]; break }
          if (hit != "") { sel[hit] = 1; added = 1; hit = "" }
        }
      } while (added)
      for (i = 1; i <= n; i++) if (id[i] in sel) print name[i], svc[i]
    }'
}
hostdb_old_stack_remove(){ # : the applications stop first, then the sources read the last changes, then the rest stops
  local list apps rest c svc
  list="$(hostdb_old_stack)"
  [ -n "$list" ] || return 0
  apps=''; rest=''
  while read -r c svc; do
    case "${HOSTDB_KEEP_SERVICES}" in *" ${svc} "*) rest="${rest} ${c}" ;; *) apps="${apps} ${c}" ;; esac
  done <<EOF
$list
EOF
  if [ -n "$apps" ]; then
    info "stopping the old stack's applications:${apps}"
    ct stop -t 60 $apps >/dev/null 2>&1 || true
    if [ -n "$(ct ps --filter name='^kafka-connect$' --format '{{.Names}}' 2>/dev/null)" ]; then
      info "waiting 60 s for the source connectors to read the last database changes"
      sleep 60
    fi
  fi
  [ -z "$rest" ] || { info "stopping the old stack's databases and Kafka:${rest}"; ct stop -t 120 $rest >/dev/null 2>&1 || true; }
  ct rm --depend $apps $rest >/dev/null || fail "could not remove the old containers:${apps}${rest}"
  ok "old containers removed (volumes kept; task 050 copies the databases to this Mac's servers, task 080 starts the stack)"
}

hostdb_setup(){
  local f changed_my=0 changed_pg=0 label body p holder
  for f in "$(pin_get CLINIC_MYSQL_FORMULA)" "$(pin_get CLINIC_POSTGRES_FORMULA)" "$(pin_get CLINIC_BACKUP_FORMULA)"; do
    [ -n "$f" ] || fail "CLINIC_MYSQL_FORMULA, CLINIC_POSTGRES_FORMULA and CLINIC_BACKUP_FORMULA must be set in ${VERSIONS_FILE}"
    if brew list --formula "$f" >/dev/null 2>&1; then skip "$f installed"; else brew_install "$f"; fi
    brew pin "$f" >/dev/null 2>&1 || true   # brew upgrade leaves it alone: MySQL data cannot go back a version
  done
  [ -x "$(mysql_bin mysqld)" ] && [ -x "$(pg_bin postgres)" ] || fail "mysqld or postgres missing under /opt/homebrew/opt: brew reinstall $(pin_get CLINIC_MYSQL_FORMULA) $(pin_get CLINIC_POSTGRES_FORMULA)"

  [ -n "${CT:-}" ] || setup_compose
  hostdb_old_stack_remove

  mkdir -p "${DB_DIR}" "${CLINIC_DIR}/config/mysql"; chmod 700 "${DB_DIR}"
  touch "${DB_DIR}/.metadata_never_index"   # Spotlight stays out of the data files
  hostdb_mysql_cnf | hostdb_write "${MYSQL_CNF}" && changed_my=1
  if [ ! -d "${MYSQL_DATADIR}/mysql" ]; then
    rm -rf "${MYSQL_DATADIR:?}"
    "$(mysql_bin mysqld)" --defaults-file="${MYSQL_CNF}" --initialize-insecure >/dev/null 2>&1 \
      || fail "mysqld --initialize-insecure failed: tail ${DB_DIR}/mysqld.err"
    ok "MySQL data directory made: ${MYSQL_DATADIR} (task 050 sets the root password)"
  else skip "MySQL data directory ${MYSQL_DATADIR}"; fi

  if [ ! -f "${PG_DATADIR}/PG_VERSION" ]; then
    rm -rf "${PG_DATADIR:?}"
    "$(pg_bin initdb)" -D "${PG_DATADIR}" -U postgres -E UTF8 --locale=en_US.UTF-8 --auth-local=trust --auth-host=scram-sha-256 >/dev/null \
      || fail "initdb ${PG_DATADIR} failed"
    ok "Postgres data directory made: ${PG_DATADIR}"
  else skip "Postgres data directory ${PG_DATADIR}"; fi
  grep -q "^include 'bahmni.conf'" "${PG_DATADIR}/postgresql.conf" || printf "\ninclude 'bahmni.conf'\n" >> "${PG_DATADIR}/postgresql.conf"
  hostdb_pg_conf | hostdb_write "${PG_DATADIR}/bahmni.conf" && changed_pg=1
  hostdb_pg_hba | hostdb_write "${PG_DATADIR}/pg_hba.conf" && changed_pg=1

  for p in 3306:mysqld 5432:postgres; do
    holder="$(hostdb_port_holder "${p%%:*}")"
    [ -z "$holder" ] || [ "$holder" = "${p#*:}" ] || fail "port ${p%%:*} is held by '${holder}', not this clinic's ${p#*:}: stop it (lsof -nP -iTCP:${p%%:*} -sTCP:LISTEN)"
  done

  for label in "${MYSQL_DAEMON_LABEL}" "${POSTGRES_DAEMON_LABEL}" "${BACKUP_DAEMON_LABEL}"; do
    body="$(hostdb_daemon_plist "$label")"
    f="$(hostdb_plist_path "$label")"
    if [ "$body" != "$(cat "$f" 2>/dev/null)" ]; then
      tmp="$(mktemp)"; printf '%s\n' "$body" > "$tmp"
      plutil -lint "$tmp" >/dev/null || { rm -f "$tmp"; fail "the rendered ${label} plist does not lint"; }
      if launchctl print "system/${label}" >/dev/null 2>&1; then
        sudo -n launchctl bootout "system/${label}" 2>/dev/null || true
        # bootout returns before the service is gone (it waits for the server to stop, up to ExitTimeOut)
        for p in $(seq 1 310); do launchctl print "system/${label}" >/dev/null 2>&1 || break; sleep 1; done
      fi
      sudo -n install -m 644 -o root -g wheel "$tmp" "$f" || { rm -f "$tmp"; fail "writing ${f} needs sudo: the installer asks for it when it starts; run it from a terminal"; }
      rm -f "$tmp"
      ok "LaunchDaemon ${label} written: ${f}"
    fi
    if launchctl print "system/${label}" >/dev/null 2>&1; then skip "LaunchDaemon ${label} loaded"
    else
      sudo -n launchctl bootstrap system "$f" || fail "sudo launchctl bootstrap system ${f} failed"
      case "$label" in
        "${MYSQL_DAEMON_LABEL}") changed_my=0; ok "LaunchDaemon ${label} loaded: it starts at boot, without a login, and again whenever it stops" ;;
        "${POSTGRES_DAEMON_LABEL}") changed_pg=0; ok "LaunchDaemon ${label} loaded: it starts at boot, without a login, and again whenever it stops" ;;
        *) ok "LaunchDaemon ${label} loaded: at boot and every hour within BACKUP_HOURS (default 7-18) it dumps the databases and stores them as a restic snapshot in BACKUP_DIR (default ~/bahmni-backups)" ;;
      esac
    fi
  done

  hostdb_wait mysql 300 || fail "MySQL on this Mac is not answering after 5 min: tail ${DB_DIR}/mysqld.err ~/Library/Logs/bahmni-mysql.err"
  hostdb_wait postgres 120 || fail "Postgres on this Mac is not answering after 2 min: tail ~/Library/Logs/bahmni-postgres.err"
  if [ "$changed_my" = 1 ]; then hostdb_restart mysql || fail "MySQL did not come back after its restart for the new ${MYSQL_CNF}"; ok "MySQL restarted for its new settings"; fi
  if [ "$changed_pg" = 1 ]; then hostdb_restart postgres || fail "Postgres did not come back after its restart for its new settings"; ok "Postgres restarted for its new settings"; fi
  ok "MySQL $("$(mysql_bin mysqld)" --version | awk '{print $3}') and Postgres $("$(pg_bin postgres)" --version | awk '{print $3}') answer on this Mac (data in ${DB_DIR})"
}
