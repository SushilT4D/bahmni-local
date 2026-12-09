#!/usr/bin/env bash
# Makes sure this clinic's patients are Odoo customers. Without that, a bill for a patient registered before
# Odoo's patient feed was parked fails ("Patient Id not found in Odoo") and odoo-connect cannot retry it.
# scripts/load-patients-to-odoo.sh queues the missing ones for odoo-connect; it runs as a LaunchAgent so a
# long load continues after a power cut, and at every login it tops up anything still missing, then exits.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
begin_task "96 · clinic patients in Odoo"
LABEL="org.bahmni.load-patients-to-odoo"
PLIST="${HOME}/Library/LaunchAgents/${LABEL}.plist"
LOG="${HOME}/Library/Logs/load-patients-to-odoo.log"
SCRIPT="${CLINIC_DIR}/scripts/load-patients-to-odoo.sh"
[ -x "$SCRIPT" ] || fail "missing ${SCRIPT}"
[ "${DRY}" = 1 ] && { info "would: count the clinic patients (MRN prefix ${MRN_PREFIX:-?}) missing in Odoo; install ${LABEL} (runs at login, restarts until the load completes; log ${LOG})"; exit 0; }

info "counting this clinic's patients missing in Odoo"
counts="$(DRY=1 bash "$SCRIPT" 2>&1 || true)"
printf '%s\n' "$counts" | grep -E 'to load:|patients in OpenMRS|another loader' | sed 's/^ *//' | while IFS= read -r l; do info "$l"; done || true

mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>${LABEL}</string>
	<key>ProgramArguments</key>
	<array><string>/bin/bash</string><string>${SCRIPT}</string></array>
	<key>EnvironmentVariables</key>
	<dict><key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string></dict>
	<key>RunAtLoad</key><true/>
	<!-- Restart after a failure (e.g. containers still starting after boot); stop once a run completes. -->
	<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
	<key>ThrottleInterval</key><integer>300</integer>
	<key>ProcessType</key><string>Background</string>
	<key>StandardOutPath</key><string>${LOG}</string>
	<key>StandardErrorPath</key><string>${LOG}</string>
</dict>
</plist>
EOF
# bootout returns before the agent is gone; loading it again too soon fails with "5: Input/output error".
launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
for _ in $(seq 1 20); do launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1 || break; sleep 0.5; done
loaded=0
for _ in 1 2 3 4 5; do launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null && { loaded=1; break; }; sleep 2; done
[ "$loaded" = 1 ] || fail "could not load ${PLIST}"
launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1 || fail "${LABEL} is not loaded"
ok "${LABEL} loaded: loads missing patients now and at every login (progress: ${LOG})"
