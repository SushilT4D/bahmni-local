#!/usr/bin/env bash
# The clinic's MySQL and Postgres run on the Mac itself (Homebrew, started at boot by LaunchDaemons), with their data
# on APFS: inside the podman machine a power cut corrupted volume data, and bind mounts misbehaved in the VM.
# Both listen on 127.0.0.1 only; containers reach them as host.containers.internal (gvproxy forwards to the Mac's loopback).
# Sourced by clinic/install/lib.sh and by the clinic scripts that read or change a database.

DB_CLINIC_DIR="${CLINIC_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
DB_DIR="${DB_DIR:-${DB_CLINIC_DIR}/db}"
MYSQL_DATADIR="${DB_DIR}/mysql"; MYSQL_SOCK="${DB_DIR}/mysql.sock"; MYSQL_CNF="${DB_DIR}/my.cnf"; MYSQL_PIDFILE="${DB_DIR}/mysqld.pid"
PG_DATADIR="${DB_DIR}/postgres"; PG_SOCK_DIR="${DB_DIR}"
DB_HOST_FROM_CONTAINERS=host.containers.internal
MYSQL_DAEMON_LABEL=com.bahmni.mysql; POSTGRES_DAEMON_LABEL=com.bahmni.postgres; BACKUP_DAEMON_LABEL=com.bahmni.backup

db_pin(){ { grep -E "^$1=" "${VERSIONS_FILE:-${DB_CLINIC_DIR}/../sync/versions.env}" || true; } | head -1 | cut -d= -f2- | sed -E 's/[[:space:]]*#.*$//; s/[[:space:]]+$//'; }
mysql_bin(){ printf '/opt/homebrew/opt/%s/bin/%s' "$(db_pin CLINIC_MYSQL_FORMULA)" "$1"; }
pg_bin(){ printf '/opt/homebrew/opt/%s/bin/%s' "$(db_pin CLINIC_POSTGRES_FORMULA)" "$1"; }

db_secret(){ # KEY -> its value: the environment first, then clinic/.env
  local v; eval "v=\${$1:-}"
  if [ -z "$v" ] && [ -f "${DB_CLINIC_DIR}/.env" ]; then
    v="$({ grep -E "^$1=" "${DB_CLINIC_DIR}/.env" || true; } | head -1 | cut -d= -f2-)"
    case "$v" in \"*\") v="${v#\"}"; v="${v%\"}" ;; \'*\') v="${v#\'}"; v="${v%\'}" ;; esac
  fi
  printf '%s' "$v"
}

# my_root ARGS : the mysql client as root over the socket. pg_su ARGS : psql as postgres over the socket
# (pg_hba trusts the socket, which only the clinic's user can reach: DB_DIR is 0700).
my_root(){ MYSQL_PWD="$(db_secret MYSQL_ROOT_PASSWORD)" "$(mysql_bin mysql)" --socket="${MYSQL_SOCK}" -uroot "$@"; }
pg_su(){ "$(pg_bin psql)" -h "${PG_SOCK_DIR}" -U postgres "$@"; }
mysql_ready(){ [ "$(my_root -N -e 'select 1' 2>/dev/null)" = 1 ]; }
pg_ready(){ "$(pg_bin pg_isready)" -h "${PG_SOCK_DIR}" -U postgres -q 2>/dev/null; }
