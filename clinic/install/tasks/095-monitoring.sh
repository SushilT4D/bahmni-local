#!/usr/bin/env bash
# Installs bahmni-monitoring: the clinic status page (Uptime Kuma), health checks every minute, automatic
# repairs of known power-cut failures, and local database backups. It is a separate git project, checked
# out next to this one (MONITORING_DIR, default ~/bahmni-monitoring); its own install.sh does the work.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
begin_task "95 · monitoring and automatic repairs"
M="${MONITORING_DIR:-${HOME}/bahmni-monitoring}"
[ -x "${M}/install.sh" ] || fail "bahmni-monitoring is not checked out at ${M} (git clone it there, or set MONITORING_DIR)"
[ "${DRY}" = 1 ] && { info "would: ${M}/install.sh with CLINIC_DIR ${CLINIC_DIR} (Uptime Kuma + status-page patch, checks, repairs, backups as LaunchAgents)"; exit 0; }

MLOG="${HOME}/Library/Logs/bahmni-monitoring-install.log"; mkdir -p "$(dirname "$MLOG")"
if ! BAHMNI_CLINIC_DIR="${CLINIC_DIR}" bash "${M}/install.sh" > "$MLOG" 2>&1; then
  tail -15 "$MLOG" | while IFS= read -r l; do info "$l"; done
  fail "bahmni-monitoring did not install (full output: ${MLOG})"
fi

port="$(grep -E '^KUMA_PORT=' "${M}/config.env" | cut -d= -f2-)"; port="${port:-3001}"
curl -sf --max-time 10 -o /dev/null "http://127.0.0.1:${port}/api/entry-page" && ok "status page answers on port ${port}" \
  || fail "Uptime Kuma is not answering on port ${port}: ${M}/runtime/logs/kuma.err.log"
for a in kuma check backup; do
  launchctl print "gui/$(id -u)/org.bahmni.monitoring.${a}" >/dev/null 2>&1 || fail "LaunchAgent org.bahmni.monitoring.${a} is not loaded"
done
ok "LaunchAgents loaded: status page, checks + automatic repairs (every minute), backups"
grep -q 'bahmni:refresh-incidents' "${M}"/runtime/uptime-kuma/dist/assets/*.js 2>/dev/null && ok "status page refreshes its problem banner by itself" \
  || warn "the status-page refresh patch did not apply (Kuma version changed?): the banner needs a page reload to update"
"${M}/bin/bahmni-check" --print >/dev/null 2>&1 || true
[ -f "${M}/runtime/state/status.json" ] && ok "checks ran: ${M}/runtime/state/status.json" || fail "the checks did not produce ${M}/runtime/state/status.json"
