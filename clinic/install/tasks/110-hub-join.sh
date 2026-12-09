#!/usr/bin/env bash
# Prints the commands the operator runs on the hub to join this clinic (cloud/SETUP.md, "Per clinic"). Runs nothing on the hub.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
begin_task "110 · hub join"

if [ "${DRY}" = 1 ]; then
  info "would: print the steps the operator runs to join this clinic to the hub"
  exit 0
fi

cat <<EOF

  Next, on the hub:
    1. Run the "Setup (every session)" block in cloud/SETUP.md.
    2. SLUG=${CLINIC_SLUG}; DBS=openmrs
    3. for db in \${DBS//,/ }; do kt --create --if-not-exists --topic "\$SLUG.bahmni-\$SLUG.\$db.all" --partitions 1 --replication-factor 1; done
    4. HUB_MYSQL_CONTAINER="\$BASE_MYSQL_CONTAINER" \${BASE_DIR}/cloud/scripts/setup-connectors.sh --db "\$DBS" "\$SLUG"

EOF
