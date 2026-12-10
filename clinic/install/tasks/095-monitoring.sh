#!/usr/bin/env bash
# Installs bahmni-monitoring: the clinic status page (Uptime Kuma), health checks every minute, and automatic
# repairs of known power-cut failures. It is a separate git project, checked
# out next to this one (MONITORING_DIR from the environment or clinic/.env, default ~/bahmni-monitoring);
# its own install.sh does the work.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
begin_task "95 · monitoring and automatic repairs"
[ "${WITHOUT_MONITORING:-0}" != 1 ] || { skip "monitoring left out (--without-monitoring)"; exit 0; }
if [ -n "${MONITORING_DIR:-}" ]; then M="${MONITORING_DIR}"; from="MONITORING_DIR in the environment"
else
  M="$(env_get "${CLINIC_DIR}/.env" MONITORING_DIR 2>/dev/null || true)"; from="MONITORING_DIR in ${CLINIC_DIR}/.env"
  [ -n "$M" ] || { M="${HOME}/bahmni-monitoring"; from="the default; MONITORING_DIR in ${CLINIC_DIR}/.env names another"; }
fi
case "$M" in "~") M="${HOME}" ;; "~/"*) M="${HOME}/${M#\~/}" ;; esac   # clinic/.env is read as text, not by a shell
[ -x "${M}/install.sh" ] || fail "bahmni-monitoring is not checked out at ${M} (${from}): git clone it there"
[ "${DRY}" = 1 ] && { info "would: ${M}/install.sh with CLINIC_DIR ${CLINIC_DIR} (Uptime Kuma + status-page patch, checks and repairs as LaunchAgents)"; exit 0; }

MLOG="${HOME}/Library/Logs/bahmni-monitoring-install.log"; mkdir -p "$(dirname "$MLOG")"
if ! BAHMNI_CLINIC_DIR="${CLINIC_DIR}" bash "${M}/install.sh" > "$MLOG" 2>&1; then
  tail -15 "$MLOG" | while IFS= read -r l; do info "$l"; done
  fail "bahmni-monitoring did not install (full output: ${MLOG})"
fi

port="$(grep -E '^KUMA_PORT=' "${M}/config.env" | cut -d= -f2-)"; port="${port:-3001}"
curl -sf --max-time 10 --cacert "${CLINIC_DIR}/certs/clinic-ca.pem" -o /dev/null "https://${LAN_NAME}:${port}/api/entry-page" \
  --resolve "${LAN_NAME}:${port}:127.0.0.1" && ok "status page answers at https://${LAN_NAME}:${port}" \
  || fail "Uptime Kuma is not answering at https://${LAN_NAME}:${port}: ${M}/runtime/logs/kuma.err.log"
for a in kuma check; do
  launchctl print "gui/$(id -u)/org.bahmni.monitoring.${a}" >/dev/null 2>&1 || fail "LaunchAgent org.bahmni.monitoring.${a} is not loaded"
done
ok "LaunchAgents loaded: status page, checks + automatic repairs (every minute)"
grep -q 'bahmni:refresh-incidents' "${M}"/runtime/uptime-kuma/dist/assets/*.js 2>/dev/null && ok "status page refreshes its problem banner by itself" \
  || warn "the status-page refresh patch did not apply (Kuma version changed?): the banner needs a page reload to update"
"${M}/bin/bahmni-check" --print >/dev/null 2>&1 || true
[ -f "${M}/runtime/state/status.json" ] && ok "checks ran: ${M}/runtime/state/status.json" || fail "the checks did not produce ${M}/runtime/state/status.json"
