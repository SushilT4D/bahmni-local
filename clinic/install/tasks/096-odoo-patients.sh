#!/usr/bin/env bash
# Makes sure this clinic's patients are Odoo customers. Without that, a bill for a patient registered before
# Odoo's patient feed was parked fails ("Patient Id not found in Odoo") and odoo-connect cannot retry it.
# Runs scripts/load-patients-to-odoo.sh (queues the missing ones for odoo-connect, speeds odoo-connect's patient
# retries up from every 30 s to every second for the load, about 300 patients a minute, waits until they are created
# and puts odoo-connect back), then checks that none is missing.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
begin_task "96 · clinic patients in Odoo"
SCRIPT="${CLINIC_DIR}/scripts/load-patients-to-odoo.sh"
[ -x "$SCRIPT" ] || fail "missing ${SCRIPT}"
[ "${DRY}" = 1 ] && { info "would: load the clinic patients (MRN prefix ${MRN_PREFIX:-?}) missing in Odoo through odoo-connect, then check none is missing"; exit 0; }

DRY=0 bash "$SCRIPT" || fail "loading patients into Odoo failed (reason above); re-run: ${SCRIPT}"

left="$(DRY=1 bash "$SCRIPT" 2>&1 | sed -n 's/.*to load: \([0-9][0-9]*\).*/\1/p' | tail -1)"
[ -n "$left" ] || fail "could not count the patients missing in Odoo: DRY=1 ${SCRIPT}"
[ "$left" = 0 ] && ok "every ${MRN_PREFIX:-clinic} patient with a patient-feed event is an Odoo customer" \
  || fail "${left} patients are still missing in Odoo (odoo-connect's log says why); re-run: ${SCRIPT}"
