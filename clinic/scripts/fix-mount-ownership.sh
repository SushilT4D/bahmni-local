#!/usr/bin/env bash
# Make writable bind mounts writable by the user each service image runs as, before services start.
# Usage: scripts/fix-mount-ownership.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Load installer helpers when invoked as a standalone subprocess.
type ok >/dev/null 2>&1 || . "${HERE}/../install/lib.sh"
CLINIC_DIR="${CLINIC_DIR:-$(cd "${HERE}/.." && pwd)}"
setup_compose

begin_task "fix-mount-ownership: bind-mounted data directories"

# Services whose writable bind mounts need ownership checks.
SERVICES="odoo kafka kafka-connect mirrormaker-connect"

# Allow tests to supply a Compose config fixture.
json="${COMPOSE_JSON_FILE:-}"
cleanup_json=0
if [ -z "$json" ]; then
  json="$(mktemp)"; cleanup_json=1
  compose_json > "$json" || fail "compose config could not be read as JSON"
fi
# Keep the EXIT trap successful when no temporary config was created.
cleanup(){ if [ "$cleanup_json" = 1 ]; then rm -f "$json"; fi; }
trap cleanup EXIT

# Include only writable, in-tree bind-mounted directories from Compose config.
mounts="$(SERVICES="$SERVICES" CLINIC_DIR="$CLINIC_DIR" python3 - "$json" <<'PY'
import json, os, sys

services = os.environ["SERVICES"].split()
clinic_dir = os.path.realpath(os.environ["CLINIC_DIR"])
with open(sys.argv[1]) as f:
    data = json.load(f)
svcs = data.get("services", {}) or {}

for name in services:
    svc = svcs.get(name)
    if svc is None:
        print("SKIP\t%s\tnot in this compose profile set" % name)
        continue
    image = svc.get("image", "")
    for vol in (svc.get("volumes") or []):
        if vol.get("type") != "bind":
            continue
        if vol.get("read_only"):
            continue
        src = vol.get("source") or ""
        if not src:
            continue
        rsrc = os.path.realpath(src)
        if rsrc != clinic_dir and not rsrc.startswith(clinic_dir + os.sep):
            continue
        if not os.path.isdir(rsrc):
            continue
        print("DIR\t%s\t%s\t%s" % (name, image, src))
PY
)"

# Never touch directories containing tracked files.
tracked_dir(){
  command -v git >/dev/null 2>&1 || return 1
  [ -n "$(git -C "${CLINIC_DIR}" ls-files -- "$1" 2>/dev/null || true)" ]
}

# can_write IMAGE DIR : the image's own user creates and removes a file in DIR.
can_write(){ ct run --rm --entrypoint sh -v "${2}:/fix" "$1" -c 'f=/fix/.write-probe.$$; touch "$f" && rm -f "$f"' >/dev/null 2>&1; }

prev_service=""; svc_uid=""; svc_root=0
while true; do
  # EOF ends the generated mount list normally.
  IFS=$'\t' read -r kind a b c || break
  [ -n "$kind" ] || continue
  case "$kind" in
    SKIP)
      skip "${a}: ${b}"
      ;;
    DIR)
      service="$a"; image="$b"; dir="$c"
      rel="${dir#${CLINIC_DIR}/}"
      if tracked_dir "$dir"; then
        skip "${service}: ${rel} holds git-tracked files -- left to the login user"
        continue
      fi
      if [ "${DRY}" = 1 ]; then
        info "would check ${service} can write ${rel} (image ${image})"
        continue
      fi
      if [ "$service" != "$prev_service" ]; then
        prev_service="$service"; svc_root=0
        svc_uid="$(ct run --rm --entrypoint id "$image" -u 2>/dev/null || true)"
        [ -n "$svc_uid" ] || fail "${service}: could not read the uid ${image} runs as (${CT} run --rm --entrypoint id ${image} -u)"
        if [ "$svc_uid" = 0 ]; then
          svc_root=1
          skip "${service}: image runs as root (uid 0) -- nothing to fix"
        fi
      fi
      [ "$svc_root" = 1 ] && continue
      if can_write "$image" "$dir"; then
        ok "${service}: uid ${svc_uid} can write ${rel}"
        continue
      fi
      # virtiofs keeps the Mac's owner, so the folder is opened to every user instead of chowned.
      chmod -R a+rwX "$dir" || fail "${service}: could not chmod ${rel}"
      can_write "$image" "$dir" || fail "${service}: uid ${svc_uid} still cannot write ${rel} after chmod -R a+rwX"
      ok "${service}: ${rel} opened to all users; uid ${svc_uid} can write it"
      ;;
  esac
done <<EOF
$mounts
EOF
