#!/bin/bash
# Lists the cloud Kafka topics nothing needs; --apply deletes them.
# usage: cleanup-topics.sh [--apply]
# Kept: the .all topics, schema-changes.*, MirrorMaker's and Kafka Connect's own topics,
# Kafka's internal topics, and every topic a registered connector reads, writes or matches.
set -euo pipefail

APPLY=0
case "${1:-}" in
  --apply) APPLY=1 ;;
  "") ;;
  *) echo "usage: $0 [--apply]" >&2; exit 2 ;;
esac

C="${KAFKA_CONNECT_URL:-http://localhost:8083}"
KAFKA_CONTAINER="${KAFKA_CONTAINER:-kafka}"
BOOTSTRAP="${KAFKA_BOOTSTRAP:-kafka:29092}"
kt(){ sudo docker exec "$KAFKA_CONTAINER" kafka-topics --bootstrap-server "$BOOTSTRAP" "$@"; }

KEEP='^_|\.all$|^schema-changes\.|^mm2-|\.internal$|(^|\.)heartbeats$|(^|[-_.])(configs?|offsets?|status(es)?)($|[-_.])'

connectors="$(curl -sf --connect-timeout 5 "$C/connectors" | jq -r '.[]')" \
  || { echo "cannot reach Kafka Connect at $C" >&2; exit 1; }

used=""
regexes=""
for c in $connectors; do
  used+="$(curl -sf "$C/connectors/$c/topics" | jq -r '.[].topics[]?' || true)"$'\n'
  cfg="$(curl -sf "$C/connectors/$c/config")"
  used+="$(jq -r '.topics // empty | split(",")[] | gsub("^ +| +$"; "")' <<<"$cfg")"$'\n'
  regexes+="$(jq -r '."topics.regex" // empty' <<<"$cfg")"$'\n'
done

in_use(){
  grep -qxF -- "$1" <<<"$used" && return 0
  while IFS= read -r r; do
    [ -n "$r" ] && grep -qxE -- "$r" <<<"$1" && return 0
  done <<<"$regexes"
  return 1
}

drop=()
while IFS= read -r t; do
  [ -n "$t" ] || continue
  grep -qE -- "$KEEP" <<<"$t" && continue
  in_use "$t" && continue
  drop+=("$t")
done < <(kt --list)

if [ "${#drop[@]}" -eq 0 ]; then echo "no unneeded topics"; exit 0; fi
printf '%s\n' "${drop[@]}"
echo "${#drop[@]} unneeded topics"

if [ "$APPLY" = 0 ]; then echo "re-run with --apply to delete them"; exit 0; fi
for t in "${drop[@]}"; do kt --delete --topic "$t"; echo "deleted $t"; done
