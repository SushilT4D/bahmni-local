#!/usr/bin/env bash
# Starts the applications (OpenMRS, Odoo, OpenELIS, proxy), checks the hub logins, then starts odoo-connect last.
# On a clinic's first install it parks the feed bookmarks at the newest entries, so the readers do not replay the
# seed's history. That happens once: parking marks each markers table with a comment (scripts/db.sh), and a marked
# table is left alone, since parking again would skip whatever its reader had not processed yet.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
. "${INSTALL_DIR}/state.sh"   # STATE: a clinic installed before the comments existed
begin_task "80 · stack"
[ "${DRY}" = 1 ] && { info "would: seed-odoo-conf.sh; fix-mount-ownership.sh; compose --profile local --profile openelis up -d; wait for OpenMRS; on a first install, park the odoo-connect, OpenELIS and lab-result reader bookmarks; start odoo-connect"; exit 0; }
setup_compose; cd "${CLINIC_DIR}"; E="${CLINIC_DIR}/.env"

ensure_openmrs_jvm_opts "$E"
set -a; . "$E"; set +a
OM="${COMPOSE_PROJECT_NAME}-openmrs-1"
OC="${COMPOSE_PROJECT_NAME}-odoo-connect-1"

bash "${CLINIC_DIR}/scripts/seed-odoo-conf.sh" || fail "seed-odoo-conf.sh reported a FAIL above"

bash "${CLINIC_DIR}/scripts/fix-mount-ownership.sh" || fail "fix-mount-ownership.sh reported a FAIL above"

# forms-guard:begin
. "${INSTALL_DIR}/forms.sh"
v="$(forms_mount_verdict "${FORMS_DIR:-${FORMS_FROZEN_DIR}}" "${FORMS_READ_ONLY:-false}" "${FORMS_REPO_URL:-}")" || fail "$v"
ok "forms: ${v#ok }"
fdir="${FORMS_DIR:-${FORMS_FROZEN_DIR}}"
strict=0; [ -n "${FORMS_REPO_URL:-}" ] && strict=1
forms_rowfile_gate "$fdir" "$strict"

# forms-guard:end
# initializer-guard:begin
. "${INSTALL_DIR}/initializer.sh"
v="$(initializer_domains_verdict "${OPENMRS_INITIALIZER_DOMAINS:-${INITIALIZER_DOMAINS_DEFAULT}}" "${BAHMNI_CONFIG_DIR:-${CLINIC_DIR}/extracted/bahmni_config}")" || fail "$v"
ok "initializer domains: ${v#ok }"

# initializer-guard:end
# The seed holds the hub's password for the OpenMRS feed login, so it is set to this node's OPENMRS_ATOMFEED_PASSWORD
# (sha512 of password + salt, hex) and any lockout from failed logins is cleared. This runs before OpenMRS starts:
# OpenMRS caches users, so a change made while it runs is not seen until it restarts.
# users is a [down] table: a later hub change to this login's row brings the hub's password back.
case "${OPENMRS_ATOMFEED_USER}" in ''|*[!A-Za-z0-9._-]*) fail "OPENMRS_ATOMFEED_USER '${OPENMRS_ATOMFEED_USER}' must be letters, digits and . _ -" ;; esac
omrs_sql(){ my_root -N openmrs; }
info "waiting up to 2 min for MySQL to answer"
my_up=0; for i in $(seq 1 24); do mysql_ready && { my_up=1; break; }; sleep 5; done
[ "$my_up" = 1 ] || fail "MySQL on this Mac is not answering: launchctl print system/${MYSQL_DAEMON_LABEL}; tail ${DB_DIR}/mysqld.err"
row="$(printf "select password, salt from users where username = '%s' and retired = 0;\n" "${OPENMRS_ATOMFEED_USER}" | omrs_sql | tr -d '\r')"
[ -n "$row" ] || fail "OpenMRS has no active login '${OPENMRS_ATOMFEED_USER}' (OPENMRS_ATOMFEED_USER in clinic/.env)"
have="${row%%$'\t'*}"; salt="${row#*$'\t'}"
want="$(printf '%s%s' "${OPENMRS_ATOMFEED_PASSWORD}" "$salt" | shasum -a 512 | cut -d' ' -f1)"
printf "delete p from user_property p join users u on u.user_id = p.user_id where u.username = '%s' and p.property in ('loginAttempts', 'lockoutTimestamp');\n" "${OPENMRS_ATOMFEED_USER}" | omrs_sql >/dev/null \
  || fail "could not clear OpenMRS login ${OPENMRS_ATOMFEED_USER}'s lockout"
if [ "$have" = "$want" ]; then skip "OpenMRS login ${OPENMRS_ATOMFEED_USER} already has OPENMRS_ATOMFEED_PASSWORD"
else
  printf "update users set password = '%s' where username = '%s';\n" "$want" "${OPENMRS_ATOMFEED_USER}" | omrs_sql >/dev/null \
    || fail "could not set OpenMRS login ${OPENMRS_ATOMFEED_USER}'s password"
  ok "OpenMRS login ${OPENMRS_ATOMFEED_USER} set to OPENMRS_ATOMFEED_PASSWORD (the seed held the hub's)"
fi

feeds_parked(){ markers_parked_pg odoo public && markers_parked_pg openelis clinlims; }
reader_parked(){ markers_parked_my openmrs; }
# A clinic installed before the comments existed was parked then: its tables get the comment, its bookmarks stay.
if [ "$(stamp_get STATE)" = SEEDED ]; then
  feeds_parked || { markers_mark_pg odoo public && markers_mark_pg openelis clinlims && ok "feed bookmarks of this installed clinic marked as parked (left where they are)"; } \
    || fail "could not mark the odoo and openelis markers tables as parked"
  reader_parked || { markers_mark_my openmrs && ok "lab-result reader bookmark of this installed clinic marked as parked (left where it is)"; } \
    || fail "could not mark openmrs.markers as parked"
fi
( cd "${CLINIC_DIR}" && ${COMPOSE_CMD} --profile local --profile openelis up -d >/dev/null )
if feeds_parked; then skip "feed bookmarks were parked at this clinic's first install: odoo-connect and OpenELIS carry on from theirs"
else ensure_stopped "$OC" && ok "odoo-connect parked until its markers are set" || fail "odoo-connect will not stay stopped: ${COMPOSE_CMD} ps odoo-connect"; fi
url="https://localhost/openmrs/ws/rest/v1/session"

boot_s="${OPENMRS_BOOT_TIMEOUT_S:-3600}"
info "waiting up to $((boot_s/60)) min for OpenMRS through the proxy (override by setting OPENMRS_BOOT_TIMEOUT_S)"
rc=0; wait_for_http_or_restart "$url" "$boot_s" "$OM" || rc=$?
case "$rc" in
  0) ok "OpenMRS answers at ${url}" ;;
  2) fail "OpenMRS is crash-looping (its log lines are above): ${COMPOSE_CMD} logs openmrs" ;;
  *) last="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || true)"
     if [ "$last" = 302 ]; then
       fail "OpenMRS is still starting after $((boot_s/60)) min (the proxy answers 302, its startup page) -- not a crash. Let it finish, then resume --from 080; a larger OPENMRS_BOOT_TIMEOUT_S waits longer"
     else
       fail "OpenMRS did not answer within $((boot_s/60)) min (last HTTP code: ${last:-none}): ${COMPOSE_CMD} logs openmrs proxy"
     fi ;;
esac

omrs_login(){ # USER PASS -> 0 if OpenMRS authenticates them
  local reply
  reply="$(curl -sk --max-time 20 -u "$1:$2" "$url" 2>/dev/null)" || reply=""
  has_text "$reply" '"authenticated":true'
}

if omrs_login "${OPENMRS_ATOMFEED_USER}" "${OPENMRS_ATOMFEED_PASSWORD}"; then ok "OpenMRS accepts OPENMRS_ATOMFEED_USER"
else
  info "OpenMRS refuses ${OPENMRS_ATOMFEED_USER} with the password it holds on disk: it cached the login before the change; restarting it once"
  ct restart "$OM" >/dev/null || fail "could not restart ${OM}"
  info "waiting up to $((boot_s/60)) min for OpenMRS to answer again"
  rc=0; wait_for_http_or_restart "$url" "$boot_s" "$OM" || rc=$?
  [ "$rc" = 0 ] || fail "OpenMRS did not come back after its restart: ${COMPOSE_CMD} logs openmrs proxy"
  omrs_login "${OPENMRS_ATOMFEED_USER}" "${OPENMRS_ATOMFEED_PASSWORD}" && ok "OpenMRS accepts OPENMRS_ATOMFEED_USER after its restart" \
    || fail "OpenMRS refuses ${OPENMRS_ATOMFEED_USER} even after a restart, though its stored password matches OPENMRS_ATOMFEED_PASSWORD: ${COMPOSE_CMD} logs openmrs"
fi

odoo_login_ok(){
  python3 - "${ODOO_ATOMFEED_USER}" "${ODOO_ATOMFEED_PASSWORD}" "${ODOO_PORT:-8069}" <<'PY2' 2>/dev/null
import sys, xmlrpc.client
u, p, port = sys.argv[1:4]
try:
    sys.exit(0 if xmlrpc.client.ServerProxy(f"http://localhost:{port}/xmlrpc/2/common").authenticate("odoo", u, p, {}) else 1)
except Exception:
    sys.exit(1)
PY2
}

just_parked=0
if ! feeds_parked; then
  just_parked=1
  bash scripts/park-feed-markers.sh || fail "the feed bookmarks were not parked (reason above); odoo-connect is not started"
fi

# The seed carries the hub's password for OpenELIS's feed login; login_user is node-local, so it is set to this node's
# OPENELIS_ATOMFEED_PASSWORD, encrypted by OpenELIS's own phl.util.Crypto (the value its login compares against).
OE="${COMPOSE_PROJECT_NAME}-openelis-1"; oe_user="${OPENELIS_ATOMFEED_USER:-atomfeed}"
enc="$(ct exec -e PW="${OPENELIS_ATOMFEED_PASSWORD}" "$OE" sh -c 'jrunscript -cp /run/bahmni-lab/bahmni-lab/WEB-INF/lib/crypto.jar -e "print(new Packages.phl.util.Crypto().getEncrypt(java.lang.System.getenv(\"PW\")))"' < /dev/null 2>/dev/null | tr -d '\r\n' || true)"
case "$enc" in ''|*[!A-Za-z0-9+/=]*) fail "OpenELIS's phl.util.Crypto in ${OE} did not encrypt OPENELIS_ATOMFEED_PASSWORD (got '${enc}')" ;; esac
have="$(pg_su -d openelis -Atc "select password from clinlims.login_user where login_name = '${oe_user}'" < /dev/null)"
[ -n "$have" ] || fail "OpenELIS has no login_user '${oe_user}' (OPENELIS_ATOMFEED_USER): the seed's openelis database lacks the feed login"
if [ "$have" = "$enc" ]; then skip "OpenELIS login ${oe_user} already has OPENELIS_ATOMFEED_PASSWORD"
else
  pg_su -d openelis -v ON_ERROR_STOP=1 -qc "update clinlims.login_user set password = '${enc}' where login_name = '${oe_user}'" < /dev/null \
    || fail "could not set OpenELIS login ${oe_user}'s password"
  ok "OpenELIS login ${oe_user} set to OPENELIS_ATOMFEED_PASSWORD (the seed held the hub's)"
fi

if reader_parked; then skip "lab-result reader bookmark was parked at this clinic's first install: OpenMRS carries on from it"
else
  bash scripts/start-lab-result-reader.sh || fail "OpenMRS's lab-result reader was not started (reason above); odoo-connect is not started"
fi

# res_users is node-local (sync/unsynced-allowlist.conf), so the feed login's password is set to this node's
# ODOO_ATOMFEED_PASSWORD, hashed by Odoo's own passlib context.
ODC="${COMPOSE_PROJECT_NAME}-odoo-1"
info "waiting up to 2 min for Odoo to answer"
up=0; for i in $(seq 1 12); do curl -s --max-time 5 -o /dev/null "http://localhost:${ODOO_PORT:-8069}/web/webclient/version_info" -H 'Content-Type: application/json' -d '{}' && { up=1; break; }; sleep 10; done
[ "$up" = 1 ] || fail "Odoo is not answering on :${ODOO_PORT:-8069}: ${COMPOSE_CMD} logs odoo"
n_user="$(pg_su -d odoo -Atc "select count(*) from res_users where login = '${ODOO_ATOMFEED_USER}' and active" < /dev/null)"
[ "$n_user" = 1 ] || fail "Odoo has no active login '${ODOO_ATOMFEED_USER}' (ODOO_ATOMFEED_USER in clinic/.env)"
if odoo_login_ok; then skip "Odoo login ${ODOO_ATOMFEED_USER} already has ODOO_ATOMFEED_PASSWORD"
else
  hash="$(ct exec -e PW="${ODOO_ATOMFEED_PASSWORD}" "$ODC" python3 -c 'import os; from passlib.context import CryptContext; print(CryptContext(["pbkdf2_sha512"]).hash(os.environ["PW"]))' < /dev/null 2>/dev/null | tr -d '\r\n' || true)"
  case "$hash" in '$pbkdf2-sha512$'*) ;; *) fail "passlib in ${ODC} did not hash ODOO_ATOMFEED_PASSWORD" ;; esac
  pg_su -d odoo -v ON_ERROR_STOP=1 -qc "update res_users set password = '${hash}' where login = '${ODOO_ATOMFEED_USER}'" < /dev/null \
    || fail "could not set Odoo login ${ODOO_ATOMFEED_USER}'s password"
  ok "Odoo login ${ODOO_ATOMFEED_USER} set to ODOO_ATOMFEED_PASSWORD (the seed held the hub's)"
fi
info "waiting up to 2 min for Odoo to accept ODOO_ATOMFEED_USER"
ok_odoo=0; for i in $(seq 1 12); do odoo_login_ok && { ok_odoo=1; break; }; sleep 10; done
[ "$ok_odoo" = 1 ] && ok "Odoo accepts ODOO_ATOMFEED_USER" \
  || fail "Odoo refuses the Odoo feed user's password in clinic/.env (or Odoo is not answering on :${ODOO_PORT:-8069}): the hub's credential may have changed after install. Call the operator"
oc_run(){ ct inspect --format '{{.Id}} {{.State.StartedAt}} {{.State.Running}}' "$OC" 2>/dev/null || true; }
oc_before="$(oc_run)"
( cd "${CLINIC_DIR}" && ${COMPOSE_CMD} --profile local up -d odoo-connect >/dev/null )
# The watch is for a start: a container this run neither started nor recreated has nothing new to show.
if [ "$just_parked" = 0 ] && [ "$(oc_run)" = "$oc_before" ] && [ "${oc_before##* }" = true ]; then
  ok "odoo-connect was already running and this run left it alone"
else
  r0="$(ct inspect --format '{{.RestartCount}}' "$OC" 2>/dev/null || printf 0)"
  info "watching odoo-connect for 2 min: it must not restart$([ "$just_parked" = 1 ] && printf ' or replay old events')"
  sleep 120
  state="$(ct inspect --format '{{.State.Running}} {{.RestartCount}}' "$OC" 2>/dev/null || printf 'false 0')"
  [ "$state" = "true ${r0}" ] || { ct logs --tail 10 "$OC" 2>&1 | sed 's/^/    /' >&2; fail "odoo-connect is not running cleanly two minutes after start (running/restarts: ${state}; its log lines are above)"; }
  n="$(ct logs --since 2m "$OC" 2>&1 | grep -c 'Processing event' || true)"
  if [ "$just_parked" = 1 ]; then
    [ "${n:-0}" -lt 50 ] && ok "odoo-connect processed ${n} events in its first two minutes (no replay)" || fail "odoo-connect is replaying: ${n} events in two minutes -- markers did not take"
  else ok "odoo-connect running cleanly two minutes after its start: ${n} events processed"; fi
fi

