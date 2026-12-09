#!/usr/bin/env bash
# Restore a gzipped SQL dump into a component's database (mysql or postgres),
# using that component's own credentials from .env.
#
# Usage:
#   ./scripts/restore-db.sh <component> <path-to-dump.sql.gz> [--force]
#   ./scripts/restore-db.sh openmrs ./openmrs-20260101.sql.gz
#   ./scripts/restore-db.sh openelis ./openelis-dump.sql.gz --force
#   ./scripts/restore-db.sh odoo ./odoo-dump.sql.gz --force
#
# Supported components today: openmrs (mysql, on bahmni-mysql),
# openelis (postgres, sharing bahmni-postgres with odoo — namespaced by
# database name), odoo. Add more by extending component_config() below.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_DIR}"

LOCAL_ENV_FILE="${LOCAL_ENV_FILE:-${PROJECT_DIR}/.env}"

# -----------------------------
# Output
# -----------------------------
if [[ -t 1 ]]; then
  C_CYAN=$'\033[36m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
  C_RED=$'\033[31m'; C_DIM=$'\033[2m'; C_BOLD=$'\033[1m'; C_RESET=$'\033[0m'
else
  C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_DIM=""; C_BOLD=""; C_RESET=""
fi

info()  { printf '%s==>%s %s\n' "${C_CYAN}" "${C_RESET}" "$*"; }
ok()    { printf '%s✓%s  %s\n' "${C_GREEN}" "${C_RESET}" "$*"; }
warn()  { printf '%s⚠%s  %s\n' "${C_YELLOW}" "${C_RESET}" "$*"; }
fail()  { printf '%s✗%s  %s\n' "${C_RED}" "${C_RESET}" "$*" >&2; exit 1; }
dim()   { printf '%s    %s%s\n' "${C_DIM}" "$*" "${C_RESET}"; }

usage() {
  cat <<EOF
Usage: $(basename "$0") <component> <path-to-dump.sql.gz> [--force]

  component   openmrs | openelis
  dump        Path to a gzipped SQL dump (.sql.gz)
  --force     Drop and recreate the database even if it already has tables

Reads credentials for <component> from ${LOCAL_ENV_FILE}:
  openmrs   -> OPENMRS_DB_NAME / OPENMRS_DB_USERNAME / OPENMRS_DB_PASSWORD  (mysql, bahmni-mysql)
  openelis  -> OPENELIS_DB_NAME / OPENELIS_DB_USER / OPENELIS_DB_PASSWORD  (postgres, bahmni-postgres)
  odoo      -> ODOO_DB_NAME / ODOO_DB_USER / ODOO_DB_PASSWORD  (postgres, bahmni-postgres)
EOF
}

env_value() {
  local key="$1" file="${2:-$LOCAL_ENV_FILE}"
  grep -E "^${key}=" "$file" 2>/dev/null | head -1 | cut -d '=' -f 2- | tr -d '"' | tr -d "'" || true
}

resolve_container() {
  local service="$1"
  local name
  # Prefer the compose service label — robust to podman-compose's
  # <project>_<service>_<n> naming (e.g. bahmni-local_bahmni-postgres_1).
  name="$(podman ps -a --filter "label=com.docker.compose.service=${service}" --format '{{.Names}}' | head -1 || true)"
  if [[ -n "$name" ]]; then
    echo "$name"
    return 0
  fi
  if podman ps -a --format '{{.Names}}' | grep -qx "${service}"; then
    echo "${service}"
    return 0
  fi
  name="$(podman ps -a --format '{{.Names}}' | grep -E "(^|_)${service}(_[0-9]+)?$|-${service}$" | head -1 || true)"
  [[ -n "$name" ]] || return 1
  echo "$name"
}

# -----------------------------
# Args
# -----------------------------
COMPONENT=""
DUMP_FILE=""
FORCE=false
for arg in "$@"; do
  case "$arg" in
    -h|--help) usage; exit 0 ;;
    --force) FORCE=true ;;
    -*) fail "Unknown flag: $arg" ;;
    *)
      if [[ -z "$COMPONENT" ]]; then
        COMPONENT="$arg"
      elif [[ -z "$DUMP_FILE" ]]; then
        DUMP_FILE="$arg"
      else
        fail "Unexpected argument: $arg"
      fi
      ;;
  esac
done

[[ -n "$COMPONENT" && -n "$DUMP_FILE" ]] || { usage; fail "component and dump file are required"; }
[[ -f "$DUMP_FILE" ]] || fail "Dump file not found: $DUMP_FILE"
gzip -t "$DUMP_FILE" 2>/dev/null || fail "Not a valid gzip file: $DUMP_FILE"
[[ -f "$LOCAL_ENV_FILE" ]] || fail "Env file not found: $LOCAL_ENV_FILE"

# -----------------------------
# Component registry
# -----------------------------
# Sets globals: ENGINE, SERVICE, DB_NAME, DB_USER, DB_PASS,
# and (postgres only) PG_ADMIN_USER, PG_ADMIN_PASS.
component_config() {
  case "$1" in
    openmrs)
      ENGINE="mysql"
      SERVICE="bahmni-mysql"
      DB_NAME="$(env_value OPENMRS_DB_NAME)"
      DB_USER="$(env_value OPENMRS_DB_USERNAME)"
      DB_PASS="$(env_value OPENMRS_DB_PASSWORD)"
      MYSQL_ROOT_PW="$(env_value MYSQL_ROOT_PASSWORD)"
      [[ -n "$MYSQL_ROOT_PW" ]] || fail "MYSQL_ROOT_PASSWORD missing in ${LOCAL_ENV_FILE}"
      ;;
    openelis)
      ENGINE="postgres"
      SERVICE="bahmni-postgres"
      DB_NAME="$(env_value OPENELIS_DB_NAME)"
      DB_USER="$(env_value OPENELIS_DB_USER)"
      DB_PASS="$(env_value OPENELIS_DB_PASSWORD)"
      # bahmni-postgres is shared with odoo and namespaced by database. 'postgres'
      # is a dedicated server-admin superuser (see postgres-init/), distinct from
      # any app's own credentials (ODOO_DB_USER, OPENELIS_DB_USER, ...).
      PG_ADMIN_USER="postgres"
      PG_ADMIN_PASS="$(env_value POSTGRES_SUPERUSER_PASSWORD)"
      [[ -n "$PG_ADMIN_PASS" ]] || fail "POSTGRES_SUPERUSER_PASSWORD missing in ${LOCAL_ENV_FILE} (needed as bahmni-postgres admin)"
      ;;
    odoo)
      ENGINE="postgres"
      SERVICE="bahmni-postgres"
      DB_NAME="$(env_value ODOO_DB_NAME)"
      DB_USER="$(env_value ODOO_DB_USER)"
      DB_PASS="$(env_value ODOO_DB_PASSWORD)"
      PG_ADMIN_USER="postgres"
      PG_ADMIN_PASS="$(env_value POSTGRES_SUPERUSER_PASSWORD)"
      [[ -n "$PG_ADMIN_PASS" ]] || fail "POSTGRES_SUPERUSER_PASSWORD missing in ${LOCAL_ENV_FILE} (needed as bahmni-postgres admin)"
      ;;
    *)
      fail "Unknown component: $1 (supported: openmrs, openelis, odoo)"
      ;;
  esac
  [[ -n "$DB_NAME" && -n "$DB_USER" && -n "$DB_PASS" ]] || fail "Missing $(echo "$1" | tr '[:lower:]' '[:upper:]')_DB_* values in ${LOCAL_ENV_FILE}"
}

component_config "$COMPONENT"

CONTAINER="$(resolve_container "$SERVICE" || true)"
[[ -n "$CONTAINER" ]] || fail "No running container found for service '${SERVICE}'. Is it started (podman-compose up -d ${SERVICE})?"
ok "Using container ${CONTAINER} for ${COMPONENT} (${ENGINE})"

# -----------------------------
# MySQL restore (openmrs)
# -----------------------------
restore_mysql() {
  podman exec -i "${CONTAINER}" mysql -uroot -p"${MYSQL_ROOT_PW}" <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8 COLLATE utf8_general_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'%' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'%';
FLUSH PRIVILEGES;
SQL

  local count
  count="$(podman exec "${CONTAINER}" mysql -N -uroot -p"${MYSQL_ROOT_PW}" \
    -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${DB_NAME}';")"

  if [[ "${count:-0}" -gt 0 ]]; then
    if [[ "$FORCE" != true ]]; then
      fail "Database '${DB_NAME}' already has ${count} table(s). Re-run with --force to drop and reload."
    fi
    warn "'${DB_NAME}' has ${count} table(s) — --force set, dropping and recreating"
    podman exec -i "${CONTAINER}" mysql -uroot -p"${MYSQL_ROOT_PW}" <<SQL
DROP DATABASE IF EXISTS \`${DB_NAME}\`;
CREATE DATABASE \`${DB_NAME}\` CHARACTER SET utf8 COLLATE utf8_general_ci;
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'%';
FLUSH PRIVILEGES;
SQL
  else
    ok "'${DB_NAME}' is empty — safe to load"
  fi

  # Load as root, not as DB_USER: real-world dumps commonly carry
  # DEFINER=... clauses (views/triggers/events) or session-level SET
  # statements that need SUPER, which the app's own account doesn't have.
  # (Matches scripts/pull-openmrs-db.sh's existing convention.)
  info "Loading ${DUMP_FILE} into '${DB_NAME}' (as root)…"
  gunzip -c "$DUMP_FILE" | podman exec -i "${CONTAINER}" mysql -uroot -p"${MYSQL_ROOT_PW}" "${DB_NAME}"

  # Re-assert grants in case the dump rewrote users/grants oddly.
  podman exec -i "${CONTAINER}" mysql -uroot -p"${MYSQL_ROOT_PW}" <<SQL
CREATE USER IF NOT EXISTS '${DB_USER}'@'%' IDENTIFIED BY '${DB_PASS}';
ALTER USER '${DB_USER}'@'%' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'%';
FLUSH PRIVILEGES;
SQL

  count="$(podman exec "${CONTAINER}" mysql -N -uroot -p"${MYSQL_ROOT_PW}" \
    -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${DB_NAME}';")"
  ok "Restore complete — ${count} table(s) in '${DB_NAME}'"
}

# -----------------------------
# Postgres restore (openelis, odoo; on shared bahmni-postgres)
# -----------------------------
pg_admin() {
  # Run a psql command as the server admin against a given maintenance db.
  local db="$1" sql="$2"
  podman exec -i -e PGPASSWORD="${PG_ADMIN_PASS}" "${CONTAINER}" \
    psql -v ON_ERROR_STOP=1 -U "${PG_ADMIN_USER}" -d "${db}" -c "${sql}"
}

restore_postgres() {
  local role_exists db_exists count

  role_exists="$(podman exec -e PGPASSWORD="${PG_ADMIN_PASS}" "${CONTAINER}" \
    psql -tA -U "${PG_ADMIN_USER}" -d postgres -c "SELECT 1 FROM pg_roles WHERE rolname='${DB_USER}';")"
  if [[ "$role_exists" != "1" ]]; then
    info "Role '${DB_USER}' does not exist on ${SERVICE} — creating"
    pg_admin postgres "CREATE ROLE \"${DB_USER}\" LOGIN PASSWORD '${DB_PASS}';"
  else
    pg_admin postgres "ALTER ROLE \"${DB_USER}\" WITH LOGIN PASSWORD '${DB_PASS}';"
  fi

  db_exists="$(podman exec -e PGPASSWORD="${PG_ADMIN_PASS}" "${CONTAINER}" \
    psql -tA -U "${PG_ADMIN_USER}" -d postgres -c "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}';")"

  if [[ "$db_exists" == "1" ]]; then
    count="$(podman exec -e PGPASSWORD="${PG_ADMIN_PASS}" "${CONTAINER}" \
      psql -tA -U "${PG_ADMIN_USER}" -d "${DB_NAME}" -c "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='public';")"
    if [[ "${count:-0}" -gt 0 ]]; then
      if [[ "$FORCE" != true ]]; then
        fail "Database '${DB_NAME}' already has ${count} table(s). Re-run with --force to drop and reload."
      fi
      warn "'${DB_NAME}' has ${count} table(s) — --force set, dropping and recreating"
      pg_admin postgres "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='${DB_NAME}' AND pid<>pg_backend_pid();"
      pg_admin postgres "DROP DATABASE IF EXISTS \"${DB_NAME}\";"
      pg_admin postgres "CREATE DATABASE \"${DB_NAME}\" OWNER \"${DB_USER}\";"
    else
      ok "'${DB_NAME}' is empty — safe to load"
    fi
  else
    info "Database '${DB_NAME}' does not exist on ${SERVICE} — creating"
    pg_admin postgres "CREATE DATABASE \"${DB_NAME}\" OWNER \"${DB_USER}\";"
  fi

  # Load as the postgres superuser, not as DB_USER: real-world dumps commonly
  # carry ALTER ... OWNER TO, CREATE EXTENSION, or other statements that need
  # superuser, which the app's own role doesn't have. DB_USER still ends up
  # owning the database (set above), so the app can use it normally after.
  info "Loading ${DUMP_FILE} into '${DB_NAME}' (as ${PG_ADMIN_USER})…"
  gunzip -c "$DUMP_FILE" | podman exec -i -e PGPASSWORD="${PG_ADMIN_PASS}" "${CONTAINER}" \
    psql -v ON_ERROR_STOP=1 -U "${PG_ADMIN_USER}" -d "${DB_NAME}"

  count="$(podman exec -e PGPASSWORD="${PG_ADMIN_PASS}" "${CONTAINER}" \
    psql -tA -U "${PG_ADMIN_USER}" -d "${DB_NAME}" -c "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='public';")"
  ok "Restore complete — ${count} table(s) in '${DB_NAME}'"
}

case "$ENGINE" in
  mysql) restore_mysql ;;
  postgres) restore_postgres ;;
esac
