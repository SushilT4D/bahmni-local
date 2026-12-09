#!/usr/bin/env bash
# Usage: scripts/dump_openmrs.sh <ssh-host> <container>
set -euo pipefail

HOST=$1
CONTAINER=$2
FILE=openmrs-$(date +%Y%m%d-%H%M%S)-t4d.sql.gz

ssh "$HOST" "docker exec $CONTAINER sh -c 'mysqldump -uroot -p\"\$MYSQL_ROOT_PASSWORD\" openmrs' | gzip > ~/$FILE"
scp "$HOST:$FILE" "$(dirname "$0")/../dumps/"
