#!/usr/bin/env bash
# Usage: scripts/dump_postgres.sh <ssh-host> <container> <database>
set -euo pipefail

HOST=$1
CONTAINER=$2
DB=$3
FILE=$DB-$(date +%Y%m%d-%H%M%S)-t4d.sql.gz

ssh "$HOST" "docker exec $CONTAINER sh -c 'pg_dump -U \"\$POSTGRES_USER\" $DB' | gzip > ~/$FILE"
scp "$HOST:$FILE" "$(dirname "$0")/../dumps/"
