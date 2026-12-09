#!/usr/bin/env bash
# Configure the heartbeat table, publication and source connectors.
# Usage: scripts/apply-slot-heartbeat.sh <odoo-source-name> <clinlims-source-name> [connect-url]
set -euo pipefail
OSRC=$1; CSRC=$2; C=${3:-http://localhost:8083}
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=db.sh
. "$here/scripts/db.sh"
# Install the heartbeat table and publication in both databases.
pg_su -d odoo     -v ON_ERROR_STOP=1 -v s=public   -v r=odoo_source     -v p=dbz_odoo_owned     -f "$here/scripts/sql/apply-slot-heartbeat.sql" | grep 'carries'
pg_su -d openelis -v ON_ERROR_STOP=1 -v s=clinlims -v r=clinlims_source -v p=dbz_clinlims_owned -f "$here/scripts/sql/apply-slot-heartbeat.sql" | grep 'carries'
# Enable heartbeat events on both source connectors.
patch() { # name schema
  curl -s "$C/connectors/$1/config" | python3 -c "
import json,sys; c=json.load(sys.stdin); s=sys.argv[1]
t=c['table.include.list'].split(','); [t.append(f'{s}.dbz_heartbeat') for _ in [0] if f'{s}.dbz_heartbeat' not in t]; c['table.include.list']=','.join(t)
c['heartbeat.interval.ms']='60000'; c['heartbeat.action.query']=f'INSERT INTO {s}.dbz_heartbeat (id, ts) VALUES (1, now()) ON CONFLICT (id) DO UPDATE SET ts = EXCLUDED.ts'
print(json.dumps(c))" "$2" > /tmp/src-hb.json
  curl -s -o /dev/null -w "$1: %{http_code}\n" -X PUT -H 'Content-Type: application/json' --data @/tmp/src-hb.json "$C/connectors/$1/config"
}
patch "$OSRC" public; patch "$CSRC" clinlims
sleep 30; for n in "$OSRC" "$CSRC"; do curl -s "$C/connectors/$n/status" | python3 -c "import json,sys; d=json.load(sys.stdin); print(sys.argv[1], d['connector']['state'], [t['state'] for t in d['tasks']])" "$n"; done
