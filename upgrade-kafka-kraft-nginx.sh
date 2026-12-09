#!/bin/bash
# =============================================================================
# upgrade-kafka-kraft-nginx.sh
#
# Replays the 2026-11-19 upgrade of the bahmni-std-cloud-package "debezium" stack:
#
#   Kafka   cp-kafka 7.6.0 + ZooKeeper  ->  cp-kafka 8.4.0 (Kafka 4.4), KRaft, no ZooKeeper
#           (via the bridge release cp 7.9.10 / Kafka 3.9 and the official ZK->KRaft
#            migration, so topics, topic IDs, data, consumer offsets and Kafka Connect
#            state are preserved in place)
#   Schema Registry 7.6.0 -> 8.4.0, Debezium Connect 3.2.4 -> 3.6.3,
#   kafka-ui provectuslabs -> kafbat, JVM-free healthchecks
#   nginx   kafka-ui-proxy nginx:alpine -> nginx:1.30.7-trixie (runtime DNS for upstream),
#           new homepage-proxy (HTTPS :3443 with the Let's Encrypt cert, homepage bound
#           to 127.0.0.1:3000), certbot deploy hook that restarts both nginx proxies.
#
# Phases (each validated before the next; state is recorded so a re-run resumes):
#   0  preflight, review diff, pull images, snapshot state, STOP stack, cold backup
#   1  ZooKeeper + broker -> 7.9.10 (Kafka 3.9), inter.broker.protocol.version=3.9
#   2  add KRaft controller in migration mode
#   3  broker in migration mode -> metadata copied ZooKeeper -> KRaft
#   4  broker switched to KRaft; Schema Registry + Connect started and checked
#   5  FINALIZE migration (point of no return), remove ZooKeeper
#   6  controller + broker -> 8.4.0 (Kafka 4.4), then feature level 4.4 (one-way)
#   7  Schema Registry 8.4.0, Debezium Connect 3.6.3, kafbat kafka-ui
#   8  nginx: kafka-ui-proxy, homepage-proxy, homepage localhost-only, certbot hook
#
# Usage (as root, on the target machine):
#   ./upgrade-kafka-kraft-nginx.sh [-d PROJECT_DIR] [--plan] [-y] [--status]
#     -d DIR     project dir containing docker-compose.yml and .env
#                (default: /App/bahmni-std-cloud-package-master)
#     --plan     no changes: render the final docker-compose.yml to a temp file and diff it
#     -y         do not ask for confirmations (including the irreversible steps)
#     --status   show which phases are done
#   Env: BACKUP_DIR (default: <parent of project dir>/kafka-migration-backup)
#
# Rollback: until phase 5 completes, restore the cold backup taken in phase 0
# (instructions are printed if anything fails). After phase 5 the cold backup is the
# only way back. Downtime: the Kafka stack is stopped from phase 0 until phase 7.
# =============================================================================
set -Eeuo pipefail

# ---- versions (as validated on 2026-11-19/21) --------------------------------
BRIDGE_KAFKA_IMAGE="confluentinc/cp-kafka:7.9.10"        # Kafka 3.9 (last ZK-capable)
BRIDGE_ZK_IMAGE="confluentinc/cp-zookeeper:7.9.10"
FINAL_KAFKA_IMAGE="confluentinc/cp-kafka:8.4.0"          # Kafka 4.4
KAFKA_RELEASE_VERSION="4.4"
SCHEMA_REGISTRY_IMAGE="confluentinc/cp-schema-registry:8.4.0"
CONNECT_IMAGE="quay.io/debezium/connect:3.6.3.Final"
KAFKA_UI_IMAGE="kafbat/kafka-ui:v1.5.0"
NGINX_IMAGE="nginx:1.30.7-trixie"
HOMEPAGE_HTTPS_PORT=3443
CONTROLLER_NODE_ID=3000

# ---- args --------------------------------------------------------------------
PROJECT_DIR="/App/bahmni-std-cloud-package-master"
PLAN=0; ASSUME_YES=0; STATUS_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    -d) PROJECT_DIR="$2"; shift 2 ;;
    --plan) PLAN=1; shift ;;
    -y) ASSUME_YES=1; shift ;;
    --status) STATUS_ONLY=1; shift ;;
    -h|--help) sed -n '2,45p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
PROJECT_DIR=$(cd "$PROJECT_DIR" && pwd)
COMPOSE="$PROJECT_DIR/docker-compose.yml"
BACKUP_DIR="${BACKUP_DIR:-$(dirname "$PROJECT_DIR")/kafka-migration-backup}"
STATE_DIR="$BACKUP_DIR/state"
DC=(docker compose --project-directory "$PROJECT_DIR" -f "$COMPOSE" --profile debezium)

# ---- helpers -----------------------------------------------------------------
c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_bld=$'\e[1m'; c_off=$'\e[0m'
log()  { echo "${c_bld}[$(date +%H:%M:%S)]${c_off} $*"; }
ok()   { echo "  ${c_grn}OK${c_off}  $*"; }
warn() { echo "  ${c_yel}WARN${c_off} $*"; }
die()  {
  echo "${c_red}${c_bld}ERROR:${c_off} $*" >&2
  if [ -n "${CURRENT_PHASE:-}" ]; then
    echo "Stopped in phase ${CURRENT_PHASE}. Fix the cause and re-run the script to resume." >&2
    rollback_hint >&2
  fi
  exit 1
}
trap 'die "command failed (line $LINENO): $BASH_COMMAND"' ERR

confirm() {
  [ "$ASSUME_YES" = 1 ] && return 0
  local a; read -r -p "$1 [y/N] " a </dev/tty
  [[ "$a" =~ ^[Yy]$ ]] || die "aborted by user"
}

rollback_hint() {
  cat <<EOF

  Rollback (only meaningful BEFORE phase 5 has completed):
    cd $PROJECT_DIR
    docker compose --profile debezium stop kafka-connect kafka-ui schema-registry kafka kafka-controller zookeeper
    cp $BACKUP_DIR/docker-compose.yml.orig $COMPOSE
    rm -rf ${CDP:-<CONTAINER_DATA_PATH>}/data/kafka ${CDP:-<CONTAINER_DATA_PATH>}/data/kafka-controller
    tar xzf $BACKUP_DIR/data-kafka.tgz -C ${CDP:-<CONTAINER_DATA_PATH>}/data
    # zookeeper volumes: wipe and restore from $BACKUP_DIR/zookeeper-*.tgz
    #   (see $BACKUP_DIR/zookeeper-volumes.txt for the volume -> mountpoint mapping)
    docker compose --profile debezium up -d zookeeper kafka schema-registry kafka-connect kafka-ui
EOF
}

env_get() {  # read VAR from .env, strip surrounding quotes
  local v
  v=$(grep -E "^$1=" "$PROJECT_DIR/.env" | tail -1 | cut -d= -f2-) || true
  v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
  printf '%s' "$v"
}

phase_done() { [ -f "$STATE_DIR/phase-$1.done" ]; }
mark_done()  { mkdir -p "$STATE_DIR"; date -Is > "$STATE_DIR/phase-$1.done"; ok "phase $1 complete"; }

health() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{if .State.Running}}running{{else}}stopped{{end}}{{end}}' "$1" 2>/dev/null || echo missing; }

wait_healthy() {  # container timeout_s
  local c=$1 t=${2:-300} s
  for ((i=0; i<t; i+=5)); do
    s=$(health "$c")
    if [ "$s" = healthy ] || [ "$s" = running ]; then ok "$c is $s"; return 0; fi
    sleep 5
  done
  docker logs --tail 40 "$c" 2>&1 | sed 's/^/    | /' >&2 || true
  die "$c did not become healthy within ${t}s (status: $s)"
}

wait_log() {  # container since pattern timeout_s
  local c=$1 since=$2 pat=$3 t=${4:-300} out
  for ((i=0; i<t; i+=5)); do
    out=$(docker logs --since "$since" "$c" 2>&1 || true)
    if grep -qE "$pat" <<<"$out"; then ok "$c log: /$pat/"; return 0; fi
    sleep 5
  done
  die "did not see /$pat/ in $c logs within ${t}s"
}

kx() { docker exec kafka "$@"; }   # run a Kafka CLI tool inside the broker container

# ---- docker-compose.yml block editing ------------------------------------------
# A "service block" is a 2-space-indented key under services: up to the next one
# (or the next top-level key). Whole blocks are replaced, which is robust against
# local edits inside the block (they are shown in the preflight diff).
svc_exists() { grep -qE "^  $1:[[:space:]]*$" "$COMPOSE"; }

svc_get() {
  awk -v name="$1" '
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ || /^[^[:space:]#]/ {
      h=$0; sub(/^  /,"",h); sub(/:.*/,"",h); insvc=($0 ~ /^  / && h==name) }
    insvc { print }' "$COMPOSE" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}'
}

# svc_set NAME BLOCKFILE [INSERT_AFTER]  - replace NAME, or insert after INSERT_AFTER
# svc_set NAME ""                        - delete NAME
svc_set() {
  local name=$1 bf=$2 after=${3:-} tmp mode=replace
  if ! svc_exists "$name"; then
    [ -z "$bf" ] && return 0
    [ -n "$after" ] && svc_exists "$after" || die "cannot insert service $name: anchor '$after' not found"
    mode=insert
  fi
  tmp=$(mktemp)
  awk -v name="$name" -v bf="$bf" -v after="$after" -v mode="$mode" '
    function emit(  l) { if (bf=="") return; while ((getline l < bf) > 0) print l; close(bf); print "" }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ || /^[^[:space:]#]/ {
      if (pend) { emit(); pend=0 }
      h=$0; sub(/^  /,"",h); sub(/:.*/,"",h)
      skip=0
      if ($0 ~ /^  / && mode=="replace" && h==name) { emit(); skip=1; next }
      if ($0 ~ /^  / && mode=="insert"  && h==after) { pend=1 }
    }
    skip { next }
    { print }
    END { if (pend) emit() }' "$COMPOSE" > "$tmp"
  cat "$tmp" > "$COMPOSE"; rm -f "$tmp"
}

svc_set_text() {  # NAME [INSERT_AFTER] ; block text on stdin, @@CLUSTER_ID@@ substituted
  local f; f=$(mktemp)
  sed "s/@@CLUSTER_ID@@/${CLUSTER_ID}/g" > "$f"
  svc_set "$1" "$f" "${2:-}"; rm -f "$f"
}

svc_sed() {  # NAME sed-expression : edit inside one block only
  local f; f=$(mktemp)
  svc_get "$1" | sed "$2" > "$f"
  svc_set "$1" "$f"; rm -f "$f"
}

# ---- service templates ----------------------------------------------------------
zookeeper_block() { cat <<EOF
  zookeeper:
    profiles: ["debezium"]
    image: ${BRIDGE_ZK_IMAGE}
    hostname: zookeeper
    container_name: zookeeper
    restart: always
    ports:
      - "2181:2181"
    environment:
      ZOOKEEPER_CLIENT_PORT: 2181
      ZOOKEEPER_TICK_TIME: 2000
    volumes:
      - zookeeper-data:/var/lib/zookeeper/data
      - zookeeper-logs:/var/lib/zookeeper/log
    healthcheck:
      test: ["CMD-SHELL", "curl -f http://localhost:8080/commands/ruok || exit 1"]
      interval: 10s
      timeout: 5s
      retries: 10
      start_period: 30s
EOF
}

# controller_block migration|final
controller_block() {
  local mode=$1 image
  if [ "$mode" = migration ]; then image=$BRIDGE_KAFKA_IMAGE; else image=$FINAL_KAFKA_IMAGE; fi
  cat <<EOF
  kafka-controller:
    profiles: ["debezium"]
    image: ${image}
    hostname: kafka-controller
    container_name: kafka-controller
    restart: always
    # The cp-kafka 8.x image bakes in an empty KAFKA_ADVERTISED_LISTENERS, which renders
    # "advertised.listeners=" and is rejected by Kafka 4.x on a controller-only node.
    # Unset it so the controller falls back to its listeners.
    entrypoint: ["bash", "-c", "unset KAFKA_ADVERTISED_LISTENERS; exec /etc/confluent/docker/run"]
EOF
  if [ "$mode" = migration ]; then cat <<'EOF'
    depends_on:
      zookeeper:
        condition: service_healthy
EOF
  fi
  cat <<EOF
    environment:
      # Must equal cluster.id in data/kafka/meta.properties (the ZK-era cluster id)
      CLUSTER_ID: @@CLUSTER_ID@@
      KAFKA_PROCESS_ROLES: controller
      KAFKA_NODE_ID: ${CONTROLLER_NODE_ID}
      KAFKA_CONTROLLER_QUORUM_VOTERS: ${CONTROLLER_NODE_ID}@kafka-controller:9093
      KAFKA_LISTENERS: CONTROLLER://0.0.0.0:9093
      KAFKA_CONTROLLER_LISTENER_NAMES: CONTROLLER
EOF
  if [ "$mode" = migration ]; then cat <<'EOF'
      KAFKA_LISTENER_SECURITY_PROTOCOL_MAP: CONTROLLER:PLAINTEXT,INTERNAL:PLAINTEXT,EXTERNAL:SASL_SSL
      KAFKA_INTER_BROKER_LISTENER_NAME: INTERNAL
      # ZK -> KRaft migration (removed when the migration is finalized)
      KAFKA_ZOOKEEPER_METADATA_MIGRATION_ENABLE: "true"
      KAFKA_ZOOKEEPER_CONNECT: 'zookeeper:2181'
EOF
  else cat <<'EOF'
      KAFKA_LISTENER_SECURITY_PROTOCOL_MAP: CONTROLLER:PLAINTEXT
EOF
  fi
  cat <<'EOF'
      KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR: 1
      KAFKA_TRANSACTION_STATE_LOG_MIN_ISR: 1
      KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR: 1
      KAFKA_HEAP_OPTS: "-Xms256m -Xmx512m"
    volumes:
      - "${CONTAINER_DATA_PATH}/data/kafka-controller:/var/lib/kafka/data"
      - ./kafka-healthcheck.sh:/etc/kafka/kafka-healthcheck.sh:ro
    healthcheck:
      # No-JVM probe: raw ApiVersions request over /dev/tcp (see kafka-healthcheck.sh)
      test: ["CMD", "bash", "/etc/kafka/kafka-healthcheck.sh", "localhost", "9093"]
      interval: 15s
      timeout: 10s
      retries: 10
      start_period: 30s
EOF
}

# kafka_block zk|migration|kraft IMAGE
kafka_block() {
  local mode=$1 image=$2 dep=kafka-controller pmap="INTERNAL:PLAINTEXT,EXTERNAL:SASL_SSL,CONTROLLER:PLAINTEXT"
  [ "$mode" = kraft ] || dep=zookeeper
  [ "$mode" = zk ] && pmap="INTERNAL:PLAINTEXT,EXTERNAL:SASL_SSL"
  cat <<EOF
  kafka:
    profiles: ["debezium"]
    image: ${image}
    hostname: kafka
    container_name: kafka
    restart: always
    cpus: 0.50
    depends_on:
      ${dep}:
        condition: service_healthy
    ports:
      - "9092:9092"
    environment:
      # Must equal cluster.id in data/kafka/meta.properties
      CLUSTER_ID: @@CLUSTER_ID@@
EOF
  case "$mode" in
    zk) cat <<'EOF'
      KAFKA_BROKER_ID: 1
      KAFKA_ZOOKEEPER_CONNECT: 'zookeeper:2181'
      KAFKA_INTER_BROKER_PROTOCOL_VERSION: "3.9"
EOF
    ;;
    migration) cat <<EOF
      KAFKA_BROKER_ID: 1
      KAFKA_ZOOKEEPER_CONNECT: 'zookeeper:2181'
      KAFKA_INTER_BROKER_PROTOCOL_VERSION: "3.9"
      KAFKA_ZOOKEEPER_METADATA_MIGRATION_ENABLE: "true"
      KAFKA_CONTROLLER_QUORUM_VOTERS: ${CONTROLLER_NODE_ID}@kafka-controller:9093
      KAFKA_CONTROLLER_LISTENER_NAMES: CONTROLLER
EOF
    ;;
    kraft) cat <<EOF
      KAFKA_PROCESS_ROLES: broker
      KAFKA_NODE_ID: 1
      KAFKA_CONTROLLER_QUORUM_VOTERS: ${CONTROLLER_NODE_ID}@kafka-controller:9093
      KAFKA_CONTROLLER_LISTENER_NAMES: CONTROLLER
EOF
    ;;
  esac
  cat <<EOF
      KAFKA_LISTENERS: INTERNAL://0.0.0.0:29092,EXTERNAL://0.0.0.0:9092
      KAFKA_LISTENER_SECURITY_PROTOCOL_MAP: ${pmap}
EOF
  cat <<'EOF'
      KAFKA_ADVERTISED_LISTENERS: INTERNAL://kafka:29092,EXTERNAL://${KAFKA_CLOUD_HOST}:9092
      KAFKA_INTER_BROKER_LISTENER_NAME: INTERNAL
      # SASL configuration for external clients
      KAFKA_SASL_ENABLED_MECHANISMS: PLAIN
      KAFKA_SASL_MECHANISM_INTER_BROKER_PROTOCOL: PLAIN
      KAFKA_LISTENER_NAME_EXTERNAL_PLAIN_SASL_JAAS_CONFIG: "org.apache.kafka.common.security.plain.PlainLoginModule required username=broker password=${KAFKA_PASSWORD:?} user_broker=${KAFKA_PASSWORD:?} user_app=${KAFKA_APP_PASSWORD} user_admin=${KAFKA_ADMIN_PASSWORD} ;"
      KAFKA_SSL_KEYSTORE_LOCATION: /etc/kafka/secrets/kafka.keystore.p12
      KAFKA_SSL_KEYSTORE_TYPE: PKCS12
      KAFKA_SSL_KEYSTORE_PASSWORD: ${KAFKA_KEYSTORE_PASSWORD}
      KAFKA_SSL_KEY_PASSWORD: ${KAFKA_KEYSTORE_PASSWORD}
      KAFKA_SSL_TRUSTSTORE_LOCATION: /etc/kafka/secrets/kafka.truststore.p12
      KAFKA_SSL_TRUSTSTORE_TYPE: PKCS12
      KAFKA_SSL_TRUSTSTORE_PASSWORD: ${KAFKA_TRUSTSTORE_PASSWORD}
      # End TLS
      KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR: 1
      KAFKA_TRANSACTION_STATE_LOG_MIN_ISR: 1
      KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR: 1
      KAFKA_GROUP_INITIAL_REBALANCE_DELAY_MS: 0
      KAFKA_AUTO_CREATE_TOPICS_ENABLE: 'true'
      # Extended retention for offline buffering (7 days default, increase if needed)
      KAFKA_LOG_RETENTION_HOURS: ${KAFKA_RETENTION_HOURS:-168}
      KAFKA_LOG_SEGMENT_BYTES: ${KAFKA_SEGMENT_BYTES:-1073741824}
      KAFKA_LOG_RETENTION_CHECK_INTERVAL_MS: 300000
      KAFKA_LOG_RETENTION_BYTES: ${KAFKA_RETENTION_BYTES:--1}
      KAFKA_OPTS: >-
        -Dprocess.name=kafka
    volumes:
      - "${CONTAINER_DATA_PATH}/certs/kafka/kafka.keystore.p12:/etc/kafka/secrets/kafka.keystore.p12:ro"
      - "${CONTAINER_DATA_PATH}/certs/kafka/kafka.truststore.p12:/etc/kafka/secrets/kafka.truststore.p12:ro"
      - "${CONTAINER_DATA_PATH}/data/kafka:/var/lib/kafka/data"
      - ./kafka-healthcheck.properties:/etc/kafka/healthcheck.properties:ro
      - ./kafka-healthcheck.sh:/etc/kafka/kafka-healthcheck.sh:ro
    healthcheck:
      # No-JVM probe: raw ApiVersions request over /dev/tcp (see kafka-healthcheck.sh).
      # The listener only accepts connections once the broker has caught up with
      # metadata and is serving, so a successful reply means "ready".
      test: ["CMD", "bash", "/etc/kafka/kafka-healthcheck.sh", "localhost", "29092"]
      interval: 20s
      timeout: 10s
      retries: 5
      start_period: 60s
EOF
}

schema_registry_block() { cat <<EOF
  schema-registry:
    profiles: ["debezium"]
    image: ${SCHEMA_REGISTRY_IMAGE}
EOF
  cat <<'EOF'
    hostname: schema-registry
    container_name: schema-registry
    restart: always
    depends_on:
      kafka:
        condition: service_healthy
    ports:
      - "8081:8081"
    environment:
      SCHEMA_REGISTRY_HOST_NAME: schema-registry
      SCHEMA_REGISTRY_KAFKASTORE_BOOTSTRAP_SERVERS: 'kafka:29092'
      SCHEMA_REGISTRY_LISTENERS: http://0.0.0.0:8081
    healthcheck:
      # cp 8.x images ship without curl; use bash /dev/tcp for the HTTP probe
      test: ["CMD-SHELL", "exec 3<>/dev/tcp/localhost/8081 && printf 'GET /subjects HTTP/1.0\\r\\nHost: localhost\\r\\n\\r\\n' >&3 && head -1 <&3 | grep -q ' 200 '"]
      interval: 10s
      timeout: 5s
      retries: 5
    volumes:
      - ./certs/kafka/kafka.truststore.p12:/etc/kafka/secrets/kafka.truststore.p12:ro
EOF
}

kafka_ui_block() { cat <<EOF
  kafka-ui:
    profiles: ["debezium"]
    image: ${KAFKA_UI_IMAGE}
EOF
  cat <<'EOF'
    hostname: kafka-ui
    container_name: kafka-ui
    restart: always
    expose:
      - "8080"
    environment:
      KAFKA_CLUSTERS_0_NAME: local
      KAFKA_CLUSTERS_0_BOOTSTRAPSERVERS: kafka:29092
      KAFKA_CLUSTERS_0_KAFKACONNECT_0_NAME: connect
      KAFKA_CLUSTERS_0_KAFKACONNECT_0_ADDRESS: http://kafka-connect:8083
      KAFKA_CLUSTERS_0_PROPERTIES_RETRY_BACKOFF_MS: 1000
      #Authentication
      AUTH_TYPE: "LOGIN_FORM"
      SPRING_SECURITY_USER_NAME: "admin"
      SPRING_SECURITY_USER_PASSWORD: "${KAFKA_UI_PASSWORD}"
EOF
}

homepage_proxy_block() { cat <<EOF
  homepage-proxy:
    # TLS termination for Homepage using the Bahmni Let's Encrypt cert.
    # Restarted by /etc/letsencrypt/renewal-hooks/deploy/restart-nginx-proxies.sh on renewal.
    image: ${NGINX_IMAGE}
    container_name: homepage-proxy
    depends_on:
      - homepage
    ports:
      - "${HOMEPAGE_HTTPS_PORT}:443"
EOF
  cat <<'EOF'
    volumes:
      - ${CERTIFICATE_PATH}/fullchain.pem:/etc/nginx/certs/cert.pem:ro
      - ${CERTIFICATE_PATH}/privkey.pem:/etc/nginx/certs/key.pem:ro
      - "${CONTAINER_DATA_PATH:?}/config/nginx/homepage-nginx.conf:/etc/nginx/nginx.conf:ro"
    restart: always
EOF
}

# ---- compose edits per phase (also used by --plan) --------------------------------
edit_phase1() {
  svc_set_text zookeeper <<<"$(zookeeper_block)"
  svc_set_text kafka <<<"$(kafka_block zk "$BRIDGE_KAFKA_IMAGE")"
}
edit_phase2() { svc_set_text kafka-controller zookeeper <<<"$(controller_block migration)"; }
edit_phase3() { svc_set_text kafka <<<"$(kafka_block migration "$BRIDGE_KAFKA_IMAGE")"; }
edit_phase4() { svc_set_text kafka <<<"$(kafka_block kraft "$BRIDGE_KAFKA_IMAGE")"; }
edit_phase5() {
  # finalized controller (still on the bridge image), ZooKeeper service removed
  svc_set_text kafka-controller <<<"$(controller_block final | sed "s#image: ${FINAL_KAFKA_IMAGE}#image: ${BRIDGE_KAFKA_IMAGE}#")"
  svc_set zookeeper ""
  if ! grep -q 'no longer used after the KRaft migration' "$COMPOSE"; then
    sed -i "s|^  zookeeper-data:\$|  # zookeeper-data / zookeeper-logs: no longer used after the KRaft migration ($(date +%F)).\n  # Kept so the volumes are not orphaned; remove once the backup retention period has passed.\n  zookeeper-data:|" "$COMPOSE"
  fi
}
edit_phase6() {
  svc_set_text kafka-controller <<<"$(controller_block final)"
  svc_set_text kafka <<<"$(kafka_block kraft "$FINAL_KAFKA_IMAGE")"
}
edit_phase7() {
  svc_set_text schema-registry <<<"$(schema_registry_block)"
  svc_sed kafka-connect "s#^    image: .*#    image: ${CONNECT_IMAGE}#"
  svc_set_text kafka-ui <<<"$(kafka_ui_block)"
}
edit_phase8() {
  svc_sed kafka-ui-proxy "s#^    image: .*#    image: ${NGINX_IMAGE}#"
  if svc_exists homepage; then
    if ! svc_get homepage | grep -q "127.0.0.1:3000:3000"; then
      svc_sed homepage "s#^      - ['\"]\{0,1\}3000:3000['\"]\{0,1\}[[:space:]]*\$#      \# Plain HTTP only on localhost; public access is via homepage-proxy (https :${HOMEPAGE_HTTPS_PORT})\n      - '127.0.0.1:3000:3000'#"
    fi
    svc_set_text homepage-proxy homepage <<<"$(homepage_proxy_block)"
  fi
}

# ---- files written by the script --------------------------------------------------
write_healthcheck_files() {
  cat > "$PROJECT_DIR/kafka-healthcheck.sh" <<'EOF'
#!/bin/bash
# Lightweight Kafka healthcheck - no JVM.
#
# Sends a Kafka ApiVersions (v0) request over bash's /dev/tcp and checks that the
# node answers with our correlation id and error_code 0. Unlike a plain port check,
# this proves the request-handling path (network threads -> request handlers) is
# working, not just that the listener socket is open. Works for brokers and KRaft
# controllers alike.
#
# Usage: kafka-healthcheck.sh [host] [port]      (default localhost 29092)
#
# Request bytes:
#   00 00 00 15      size = 21
#   00 12            api_key = 18 (ApiVersions)
#   00 00            api_version = 0
#   00 00 be ef      correlation_id = 0xBEEF
#   00 0b + 11 bytes client_id = "healthcheck"
# Response v0 starts with: size(4) correlation_id(4) error_code(2)

HOST=${1:-localhost}
PORT=${2:-29092}

exec 3<>"/dev/tcp/${HOST}/${PORT}" 2>/dev/null || { echo "cannot connect to ${HOST}:${PORT}"; exit 1; }
printf '\x00\x00\x00\x15\x00\x12\x00\x00\x00\x00\xbe\xef\x00\x0bhealthcheck' >&3

resp=$(timeout 5 head -c 10 <&3 | od -An -tx1 | tr -d ' \n')
exec 3<&-

# bytes 4-9 (hex chars 8-19): correlation id 0000beef + error_code 0000
if [ "${resp:8:12}" = "0000beef0000" ]; then
  exit 0
fi
echo "unexpected ApiVersions response from ${HOST}:${PORT}: '${resp}'"
exit 1
EOF
  chmod 755 "$PROJECT_DIR/kafka-healthcheck.sh"

  local p="$PROJECT_DIR/kafka-healthcheck.properties"
  if [ -d "$p" ]; then   # docker created it as a directory when the file was missing
    rmdir "$p" 2>/dev/null || mv "$p" "$BACKUP_DIR/kafka-healthcheck.properties.dir"
  fi
  cat > "$p" <<'EOF'
# Client config for running Kafka CLI tools inside the kafka container against the
# internal listener, e.g.:
#   docker exec kafka kafka-topics --bootstrap-server kafka:29092 \
#       --command-config /etc/kafka/healthcheck.properties --list
# The container healthcheck itself does not use this file (see kafka-healthcheck.sh).
security.protocol=PLAINTEXT
client.id=healthcheck
request.timeout.ms=5000
default.api.timeout.ms=10000
EOF
  chmod 644 "$p"
}

write_nginx_files() {
  local d="$CDP/config/nginx"
  mkdir -p "$d"
  [ -f "$d/kafka-ui-nginx.conf" ] && [ ! -f "$BACKUP_DIR/kafka-ui-nginx.conf.orig" ] && cp -p "$d/kafka-ui-nginx.conf" "$BACKUP_DIR/kafka-ui-nginx.conf.orig"
  cat > "$d/kafka-ui-nginx.conf" <<'EOF'
events {
    worker_connections 1024;
}

http {
    # Resolve upstream via Docker DNS at request time, so recreating the kafka-ui
    # container (new IP) does not leave nginx pointing at a stale address (502),
    # and nginx can start even while kafka-ui is down.
    resolver 127.0.0.11 valid=10s ipv6=off;

    server {
        listen 443 ssl;
        server_name _;

        ssl_certificate /etc/nginx/certs/cert.pem;
        ssl_certificate_key /etc/nginx/certs/key.pem;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_ciphers HIGH:!aNULL:!MD5;


        location / {
            set $upstream http://kafka-ui:8080;
            proxy_pass $upstream;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
        }
    }
}
EOF
  svc_exists homepage || return 0
  sed "s/@@PORT@@/${HOMEPAGE_HTTPS_PORT}/g; s/@@DOMAIN@@/${DOMAIN}/g" > "$d/homepage-nginx.conf" <<'EOF'
# TLS front end for Homepage, using the same Let's Encrypt cert as the Bahmni proxy.
# Reached at https://@@DOMAIN@@:@@PORT@@ ; homepage itself is only bound to 127.0.0.1:3000.
events {
    worker_connections 1024;
}

http {
    # Resolve upstream via Docker DNS at request time, so recreating the homepage
    # container (new IP) does not leave nginx pointing at a stale address (502).
    resolver 127.0.0.11 valid=10s ipv6=off;

    map $http_upgrade $connection_upgrade {
        default upgrade;
        ''      close;
    }

    server {
        listen 443 ssl;
        server_name _;

        ssl_certificate     /etc/nginx/certs/cert.pem;
        ssl_certificate_key /etc/nginx/certs/key.pem;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_ciphers HIGH:!aNULL:!MD5;
        ssl_session_cache shared:SSL:1m;

        add_header Strict-Transport-Security "max-age=31536000" always;

        # Plain HTTP sent to the TLS port -> redirect to https on the same port
        error_page 497 =301 https://$host:@@PORT@@$request_uri;   # @@PORT@@ = host port mapped in docker-compose

        location / {
            set $upstream http://homepage:3000;
            proxy_pass $upstream;
            proxy_http_version 1.1;
            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_set_header X-Forwarded-Host $host:@@PORT@@;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_read_timeout 120s;
        }
    }
}
EOF
}

write_certbot_hook() {
  local hook=/etc/letsencrypt/renewal-hooks/deploy/restart-nginx-proxies.sh
  if [ ! -d /etc/letsencrypt/renewal-hooks/deploy ]; then
    warn "/etc/letsencrypt/renewal-hooks/deploy not found - certbot deploy hook NOT installed"
    return 0
  fi
  sed "s/@@LINEAGE@@/${LINEAGE}/g" > "$hook" <<'EOF'
#!/bin/bash
# Certbot deploy hook: runs only after a certificate was actually renewed.
#
# The nginx front ends bind-mount ${CERTIFICATE_PATH}/fullchain.pem and privkey.pem.
# Those are symlinks into /etc/letsencrypt/archive; Docker resolves them when the
# container starts, so a renewed cert is only picked up by a container restart
# (nginx -s reload would re-read the OLD files).
#
# The main Bahmni Apache proxy is stopped/started around `certbot renew` by
# the renewal cron job, so it is not handled here.

CONTAINERS="kafka-ui-proxy homepage-proxy"

case "${RENEWED_LINEAGE:-}" in
  */@@LINEAGE@@) ;;
  *) exit 0 ;;   # some other certificate - nothing to do
esac

for c in $CONTAINERS; do
  if [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = "true" ]; then
    if docker restart "$c" >/dev/null; then
      logger -t certbot-deploy-hook "restarted $c after renewal of ${RENEWED_LINEAGE}"
    else
      logger -t certbot-deploy-hook "FAILED to restart $c after renewal of ${RENEWED_LINEAGE}"
    fi
  fi
done
exit 0
EOF
  chmod 755 "$hook"
  ok "certbot deploy hook installed: $hook (lineage $LINEAGE)"
}

# ---- state snapshot & validation ------------------------------------------------------
snapshot() {
  log "Snapshotting topics, configs, offsets, groups, connectors -> $BACKUP_DIR"
  kx kafka-topics --bootstrap-server kafka:29092 --describe > "$BACKUP_DIR/topics.before.txt"
  kx kafka-configs --bootstrap-server kafka:29092 --entity-type topics --describe > "$BACKUP_DIR/topic-configs-overrides.before.txt"
  kx kafka-configs --bootstrap-server kafka:29092 --entity-type topics --describe --all > "$BACKUP_DIR/topic-configs-all.before.txt"
  kx kafka-consumer-groups --bootstrap-server kafka:29092 --describe --all-groups > "$BACKUP_DIR/groups.before.txt" 2>/dev/null || true
  kx kafka-get-offsets --bootstrap-server kafka:29092 > "$BACKUP_DIR/end-offsets.before.txt" 2>/dev/null
  kx kafka-acls --bootstrap-server kafka:29092 --list > "$BACKUP_DIR/acls.before.txt" 2>&1 || true
  if curl -sf localhost:8083/ >/dev/null; then
    curl -s 'localhost:8083/connectors?expand=status&expand=info' > "$BACKUP_DIR/connectors.before.json"
    for c in $(curl -s localhost:8083/connectors | jq -r '.[]'); do
      echo "$c $(curl -s "localhost:8083/connectors/$c/offsets")"
    done > "$BACKUP_DIR/connector-offsets.before.txt"
  else
    warn "Kafka Connect REST not reachable on localhost:8083 - connector state not snapshotted"
  fi
  curl -s localhost:8081/subjects > "$BACKUP_DIR/schemas.before.json" 2>/dev/null || true
  ok "$(grep -c '^Topic:' "$BACKUP_DIR/topics.before.txt") topics, $(wc -l < "$BACKUP_DIR/end-offsets.before.txt") partitions"
  if ! grep -q 'SecurityDisabledException\|No Authorizer' "$BACKUP_DIR/acls.before.txt"; then
    warn "an authorizer/ACLs exist - review $BACKUP_DIR/acls.before.txt (this script does not configure an authorizer for KRaft)"
  fi
}

validate() {
  log "Validating Kafka state against the phase-0 snapshot"
  local T fail=0 missing added
  T=$(mktemp -d)
  kx kafka-topics --bootstrap-server kafka:29092 --describe > "$T/topics.txt"
  summ() { grep -E '^Topic:' "$1" | awk '{for(i=1;i<=NF;i++){if($i=="Topic:")t=$(i+1);if($i=="TopicId:")id=$(i+1);if($i=="PartitionCount:")p=$(i+1)} print t,id,p}' | sort; }
  if diff <(summ "$BACKUP_DIR/topics.before.txt") <(summ "$T/topics.txt") >/dev/null; then
    ok "topics / topic IDs / partition counts identical ($(summ "$T/topics.txt" | wc -l) topics)"
  else
    echo "  ${c_red}FAIL${c_off} topics differ:"; diff <(summ "$BACKUP_DIR/topics.before.txt") <(summ "$T/topics.txt") | sed 's/^/    /' || true; fail=1
  fi

  kx kafka-configs --bootstrap-server kafka:29092 --entity-type topics --describe > "$T/cfg.txt"
  cfgsumm() { awk '/^Dynamic configs for topic/{t=$5} /^  [a-z.]+=/{print t, $1}' "$1" | sort; }
  missing=$(comm -23 <(cfgsumm "$BACKUP_DIR/topic-configs-overrides.before.txt") <(cfgsumm "$T/cfg.txt"))
  added=$(comm -13 <(cfgsumm "$BACKUP_DIR/topic-configs-overrides.before.txt") <(cfgsumm "$T/cfg.txt"))
  [ -n "$added" ] && echo "  INFO new topic overrides (e.g. synced by remote MirrorMaker): $(echo "$added" | tr '\n' ';')"
  if [ -z "$missing" ]; then ok "all original topic config overrides preserved"
  else echo "  ${c_red}FAIL${c_off} topic overrides lost/changed: $missing"; fail=1; fi

  kx kafka-get-offsets --bootstrap-server kafka:29092 > "$T/off.txt" 2>/dev/null
  if awk -F: 'NR==FNR{a[$1":"$2]=$3;next} {k=$1":"$2; if(!(k in a)){print "    MISSING",k; bad++} else if(a[k]+0 < $3+0){print "    REGRESSED",k,a[k],"<",$3; bad++}} END{exit bad>0}' \
       "$T/off.txt" "$BACKUP_DIR/end-offsets.before.txt"; then
    ok "all $(wc -l < "$BACKUP_DIR/end-offsets.before.txt") partition end offsets >= before"
  else fail=1; fi

  grp() { awk '$4 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {print $1":"$2":"$3, $4}' "$1" | sort; }
  kx kafka-consumer-groups --bootstrap-server kafka:29092 --describe --all-groups > "$T/groups.txt" 2>/dev/null || true
  if join <(grp "$BACKUP_DIR/groups.before.txt") <(grp "$T/groups.txt") -a1 -e MISSING -o 0,1.2,2.2 \
       | awk '{if($3=="MISSING"||$3+0<$2+0){print "    GROUP PROBLEM",$0; bad++}} END{exit bad>0}'; then
    ok "$(grp "$BACKUP_DIR/groups.before.txt" | wc -l) committed consumer-group offsets present and >= before"
  else fail=1; fi
  rm -rf "$T"
  [ "$fail" = 0 ] || die "validation failed - see above"
}

wait_connectors() {
  [ -s "$BACKUP_DIR/connectors.before.json" ] || { warn "no connector snapshot - skipping connector check"; return 0; }
  local want st
  want=$(jq 'length' "$BACKUP_DIR/connectors.before.json")
  log "Waiting for $want connectors (and their tasks) to be RUNNING"
  for ((i=0; i<300; i+=10)); do
    st=$(curl -s 'localhost:8083/connectors?expand=status' 2>/dev/null || true)
    if [ -n "$st" ] && jq -e --argjson n "$want" \
         '(length == $n) and ([.[] | .status.connector.state, (.status.tasks[].state)] | all(. == "RUNNING"))' <<<"$st" >/dev/null 2>&1; then
      ok "all $want connectors RUNNING"
      if grep -q . "$BACKUP_DIR/connector-offsets.before.txt" 2>/dev/null; then
        while read -r name before; do
          now=$(curl -s "localhost:8083/connectors/$name/offsets")
          if jq -e '.offsets[]?.offset | has("file")' <<<"$before" >/dev/null 2>&1; then   # Debezium MySQL source
            echo "    $name binlog before: $(jq -c '[.offsets[].offset | {file,pos}]' <<<"$before")  now: $(jq -c '[.offsets[].offset | {file,pos}]' <<<"$now")"
          fi
        done < "$BACKUP_DIR/connector-offsets.before.txt"
      fi
      if docker logs --since "$1" kafka-connect 2>&1 | grep -qiE 'Snapshot step 1|Starting snapshot|snapshot.*(started|begin)'; then
        warn "kafka-connect log mentions a snapshot - check that a source connector did not re-snapshot"
      fi
      return 0
    fi
    sleep 10
  done
  jq -r 'to_entries[] | "    \(.key) \(.value.status.connector.state) \([.value.status.tasks[].state] | join(","))"' <<<"$st" >&2 || true
  die "connectors not all RUNNING after 300s"
}

https_check() {  # port path
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --resolve "${DOMAIN}:$1:127.0.0.1" "https://${DOMAIN}:$1$2" || true)
  if [ "$code" = 200 ]; then ok "https://${DOMAIN}:$1$2 -> 200 (certificate verified)"
  else die "https://${DOMAIN}:$1$2 returned '$code'"; fi
}

# ---- phases --------------------------------------------------------------------------
phase0() {
  log "PHASE 0: preflight, backup"
  local kimg meta free need volfile vol mp
  kimg=$(svc_get kafka | awk '/^    image:/{print $2}')
  [[ "$kimg" == confluentinc/cp-kafka:7.* ]] || die "kafka service image is '$kimg' - expected confluentinc/cp-kafka:7.x (ZooKeeper mode)"
  svc_exists zookeeper || die "no zookeeper service in $COMPOSE"
  meta="$CDP/data/kafka/meta.properties"
  grep -q '^version=0' "$meta" || die "$meta is not a ZooKeeper-mode (version=0) meta.properties"
  [ "$(health kafka)" = healthy ] || die "kafka container is not running/healthy - start the stack first"
  [ "$(health zookeeper)" = healthy ] || die "zookeeper container is not running/healthy"
  ok "ZooKeeper-mode broker found, cluster.id=$CLUSTER_ID (compose CLUSTER_ID was '$(svc_get kafka | awk '/CLUSTER_ID:/{print $2}')', will be corrected)"

  need=$(( $(du -sk "$CDP/data/kafka" | cut -f1) * 2 ))
  free=$(df -Pk "$BACKUP_DIR" | awk 'NR==2{print $4}')
  [ "$free" -gt "$need" ] || die "not enough disk space for backup in $BACKUP_DIR (need ~${need}K, free ${free}K)"
  ok "disk space ok"

  # binlog retention (best effort): Debezium resumes from its stored binlog position
  local pw dbc ret
  pw=$(env_get MYSQL_ROOT_PASSWORD); [ -n "$pw" ] || pw=$(env_get OPENMRS_DB_ROOT_PASSWORD)
  dbc=$(docker ps --format '{{.Names}}' | grep -E 'openmrsdb' | head -1 || true)
  if [ -n "$pw" ] && [ -n "$dbc" ]; then
    ret=$(docker exec -e MYSQL_PWD="$pw" "$dbc" mysql -uroot -N -e "select @@binlog_expire_logs_seconds" 2>/dev/null || true)
    if [ -n "$ret" ]; then
      if [ "$ret" -ge 86400 ]; then ok "MySQL binlog retention ${ret}s"; else warn "MySQL binlog retention only ${ret}s - keep the window short"; fi
    fi
  else
    warn "could not check MySQL binlog retention - make sure it outlasts the downtime"
  fi

  log "Pulling images (before any downtime)"
  for i in "$BRIDGE_KAFKA_IMAGE" "$BRIDGE_ZK_IMAGE" "$FINAL_KAFKA_IMAGE" "$SCHEMA_REGISTRY_IMAGE" "$CONNECT_IMAGE" "$KAFKA_UI_IMAGE" "$NGINX_IMAGE"; do
    docker pull -q "$i" >/dev/null || die "pull failed: $i"; ok "$i"
  done

  cp -p "$COMPOSE" "$BACKUP_DIR/docker-compose.yml.orig"
  install -m 600 "$PROJECT_DIR/.env" "$BACKUP_DIR/env.orig"
  render_plan "$BACKUP_DIR/docker-compose.yml.final"
  echo
  log "These are ALL changes that will be made to docker-compose.yml over the phases:"
  diff -u "$BACKUP_DIR/docker-compose.yml.orig" "$BACKUP_DIR/docker-compose.yml.final" \
    | sed 's/\(PASSWORD[^:]*: \).*/\1<redacted>/' || true
  echo
  echo "Review the diff above (saved as $BACKUP_DIR/docker-compose.yml.final). Lines removed"
  echo "from the kafka/zookeeper/schema-registry/kafka-ui blocks are local settings that"
  echo "will be replaced by the validated templates."
  confirm "Proceed? This STOPS Kafka, Schema Registry, Connect and kafka-ui for the whole upgrade."

  snapshot
  write_healthcheck_files

  log "Stopping Kafka stack for a cold backup"
  "${DC[@]}" stop kafka-connect kafka-ui schema-registry kafka zookeeper >/dev/null
  tar czf "$BACKUP_DIR/data-kafka.tgz" -C "$CDP/data" kafka $( [ -d "$CDP/data/kafka-connect" ] && echo kafka-connect )
  ok "data/kafka backed up -> $BACKUP_DIR/data-kafka.tgz"
  volfile="$BACKUP_DIR/zookeeper-volumes.txt"; : > "$volfile"
  while read -r vol dest; do
    [ -n "$vol" ] || continue
    mp=$(docker volume inspect -f '{{.Mountpoint}}' "$vol")
    tar czf "$BACKUP_DIR/zookeeper-$(basename "$dest").tgz" -C "$mp" .
    echo "$vol $mp -> zookeeper-$(basename "$dest").tgz" >> "$volfile"
    ok "volume $vol backed up"
  done < <(docker inspect zookeeper -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{.Destination}}{{println}}{{end}}{{end}}')
}

phase1() {
  log "PHASE 1: ZooKeeper + broker -> bridge release ($BRIDGE_KAFKA_IMAGE)"
  edit_phase1
  "${DC[@]}" up -d --no-deps zookeeper >/dev/null; wait_healthy zookeeper 180
  "${DC[@]}" up -d --no-deps kafka >/dev/null;     wait_healthy kafka 600
  validate
}

phase2() {
  log "PHASE 2: KRaft controller in migration mode"
  local since; since=$(date -u +%Y-%m-%dT%H:%M:%S)
  mkdir -p "$CDP/data/kafka-controller"; chown 1000:1000 "$CDP/data/kafka-controller"
  edit_phase2
  "${DC[@]}" up -d --no-deps kafka-controller >/dev/null
  wait_log kafka-controller "$since" 'waiting for brokers|WAIT_FOR_BROKERS' 180
  grep -q "cluster.id=$CLUSTER_ID" "$CDP/data/kafka-controller/meta.properties" || die "controller formatted with a different cluster id"
  ok "controller formatted with cluster.id=$CLUSTER_ID"
}

phase3() {
  log "PHASE 3: broker in migration mode (metadata ZooKeeper -> KRaft)"
  local since; since=$(date -u +%Y-%m-%dT%H:%M:%S)
  edit_phase3
  "${DC[@]}" up -d --no-deps kafka >/dev/null
  wait_log kafka-controller "$since" 'Completed migration of metadata from ZooKeeper to KRaft' 600
  docker logs --since "$since" kafka-controller 2>&1 | grep -oE '[0-9]+ records were generated.*record types were \{[^}]*\}' | head -1 | sed 's/^/    /' || true
  wait_log kafka-controller "$since" 'to DUAL_WRITE' 300
  wait_healthy kafka 600; wait_healthy kafka-controller 120
  validate
}

phase4() {
  log "PHASE 4: broker -> KRaft mode"
  local since
  edit_phase4
  "${DC[@]}" up -d --no-deps kafka >/dev/null; wait_healthy kafka 600
  docker logs kafka 2>&1 | grep -q 'Running in KRaft mode' || die "broker is not running in KRaft mode"
  validate
  log "Starting Schema Registry and Connect (current images) to verify clients"
  since=$(date -u +%Y-%m-%dT%H:%M:%S)
  "${DC[@]}" up -d --no-deps schema-registry >/dev/null; wait_healthy schema-registry 300
  "${DC[@]}" up -d --no-deps kafka-connect >/dev/null;   wait_healthy kafka-connect 300
  wait_connectors "$since"
  validate
}

phase5() {
  log "PHASE 5: finalize the migration"
  echo "  After this step ZooKeeper is no longer updated; the only way back is the cold backup."
  confirm "Finalize the ZooKeeper -> KRaft migration?"
  local since; since=$(date -u +%Y-%m-%dT%H:%M:%S)
  edit_phase5
  "${DC[@]}" up -d --no-deps kafka-controller >/dev/null
  wait_log kafka-controller "$since" 'MIGRATION to POST_MIGRATION' 180
  wait_healthy kafka-controller 180
  docker stop zookeeper >/dev/null 2>&1 || true
  docker rm zookeeper >/dev/null 2>&1 || true
  ok "zookeeper container removed (its volumes are kept)"
  "${DC[@]}" up -d --no-deps kafka >/dev/null; wait_healthy kafka 600
  validate
}

phase6() {
  log "PHASE 6: controller + broker -> $FINAL_KAFKA_IMAGE"
  edit_phase6
  "${DC[@]}" up -d --no-deps kafka-controller >/dev/null; wait_healthy kafka-controller 300
  "${DC[@]}" up -d --no-deps kafka >/dev/null;            wait_healthy kafka 600
  validate
  echo "  Raising the cluster feature level to $KAFKA_RELEASE_VERSION is one-way (no downgrade below it)."
  confirm "Upgrade feature level (metadata.version etc.) to $KAFKA_RELEASE_VERSION?"
  kx kafka-features --bootstrap-server kafka:29092 upgrade --release-version "$KAFKA_RELEASE_VERSION" 2>&1 | grep -v WARNING | sed 's/^/    /'
  kx kafka-features --bootstrap-server kafka:29092 describe 2>/dev/null | grep -q "FinalizedVersionLevel: ${KAFKA_RELEASE_VERSION}-" \
    || die "metadata.version was not raised to $KAFKA_RELEASE_VERSION"
  log "Restart test of controller and broker at the new feature level"
  docker restart kafka-controller >/dev/null; wait_healthy kafka-controller 300
  docker restart kafka >/dev/null;            wait_healthy kafka 600
  validate
}

phase7() {
  log "PHASE 7: Schema Registry, Debezium Connect, kafka-ui"
  local since; since=$(date -u +%Y-%m-%dT%H:%M:%S)
  edit_phase7
  "${DC[@]}" up -d --no-deps schema-registry >/dev/null; wait_healthy schema-registry 300
  "${DC[@]}" up -d --no-deps kafka-connect >/dev/null;   wait_healthy kafka-connect 300
  wait_connectors "$since"
  "${DC[@]}" up -d --no-deps kafka-ui >/dev/null
  validate
}

phase8() {
  log "PHASE 8: nginx front ends + certbot hook"
  write_nginx_files
  edit_phase8
  "${DC[@]}" up -d --no-deps kafka-ui-proxy >/dev/null; wait_healthy kafka-ui-proxy 60
  if svc_exists homepage; then
    "${DC[@]}" up -d --no-deps homepage homepage-proxy >/dev/null
    wait_healthy homepage 180; wait_healthy homepage-proxy 60
  fi
  write_certbot_hook
  # kafka-ui (Spring) can take ~60s to start
  for ((i=0; i<180; i+=5)); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --resolve "${DOMAIN}:9443:127.0.0.1" "https://${DOMAIN}:9443/login" || true)" = 200 ] && break
    sleep 5
  done
  https_check 9443 /login
  if svc_exists homepage; then
    https_check "$HOMEPAGE_HTTPS_PORT" /login
    if curl -s -o /dev/null --max-time 3 "http://$(hostname -I | awk '{print $1}'):3000/"; then
      warn "homepage still reachable on port 3000 from the network"
    else ok "homepage port 3000 no longer exposed to the network"; fi
  fi
}

render_plan() {  # out_file : apply all compose edits to a copy
  local out=$1 real=$COMPOSE
  cp "$real" "$out"; COMPOSE=$out
  edit_phase1; edit_phase2; edit_phase3; edit_phase4; edit_phase5; edit_phase6; edit_phase7; edit_phase8
  COMPOSE=$real
}

# ---- main -------------------------------------------------------------------------------
[ -f "$COMPOSE" ] || { echo "no docker-compose.yml in $PROJECT_DIR" >&2; exit 1; }
[ -f "$PROJECT_DIR/.env" ] || { echo "no .env in $PROJECT_DIR" >&2; exit 1; }

if [ "$STATUS_ONLY" = 1 ]; then
  for p in 0 1 2 3 4 5 6 7 8; do
    if [ -f "$STATE_DIR/phase-$p.done" ]; then echo "phase $p: done $(cat "$STATE_DIR/phase-$p.done")"; else echo "phase $p: pending"; fi
  done
  exit 0
fi

CDP=$(env_get CONTAINER_DATA_PATH); CDP=${CDP:-$PROJECT_DIR}
CERT_PATH=$(env_get CERTIFICATE_PATH)
LINEAGE=$(basename "${CERT_PATH:-unknown}")
DOMAIN=$LINEAGE
CLUSTER_ID=$(grep '^cluster.id=' "$CDP/data/kafka/meta.properties" 2>/dev/null | cut -d= -f2 || true)

if [ "$PLAN" = 1 ]; then
  [ -n "$CLUSTER_ID" ] || CLUSTER_ID="<cluster.id from meta.properties>"
  out=$(mktemp --suffix=.docker-compose.yml)
  if [ -f "$STATE_DIR/phase-0.done" ]; then echo "note: an upgrade is already in progress/done here (see --status)"; fi
  render_plan "$out"
  diff -u "$COMPOSE" "$out" | sed 's/\(PASSWORD[^:]*: \).*/\1<redacted>/' || true
  echo; echo "Rendered final file: $out   (nothing was changed)"
  docker compose --project-directory "$PROJECT_DIR" -f "$out" --profile debezium config -q && echo "compose syntax: OK"
  exit 0
fi

[ "$(id -u)" = 0 ] || { echo "run as root (needs docker and /etc/letsencrypt)" >&2; exit 1; }
for b in docker jq curl tar awk; do command -v "$b" >/dev/null || { echo "missing: $b" >&2; exit 1; }; done
[ -n "$CLUSTER_ID" ] || { echo "cannot read cluster.id from $CDP/data/kafka/meta.properties" >&2; exit 1; }
[ -n "$CERT_PATH" ] || echo "WARN: CERTIFICATE_PATH not set in .env - nginx checks will fail"

mkdir -p "$BACKUP_DIR" "$STATE_DIR"; chmod 700 "$BACKUP_DIR"
exec > >(tee -a "$BACKUP_DIR/upgrade.log") 2>&1
log "Project: $PROJECT_DIR   data: $CDP   backup/state: $BACKUP_DIR   cluster.id: $CLUSTER_ID"

for p in 0 1 2 3 4 5 6 7 8; do
  if phase_done "$p"; then log "phase $p already done - skipping"; continue; fi
  CURRENT_PHASE=$p
  "phase$p"
  "${DC[@]}" config -q 2>/dev/null || die "docker-compose.yml is no longer valid after phase $p"
  mark_done "$p"
done
CURRENT_PHASE=""

log "${c_grn}${c_bld}Upgrade complete.${c_off}"
docker ps --format '  {{.Names}}\t{{.Image}}\t{{.Status}}' | grep -E 'kafka|schema|homepage' || true
cat <<EOF

Next steps:
  - Remote MirrorMaker sites reconnect by themselves; check their lag.
  - Open port ${HOMEPAGE_HTTPS_PORT} in the cloud firewall / security group for Homepage HTTPS.
  - Keep $BACKUP_DIR and the zookeeper-* volumes until you are confident; then remove them.
EOF
