#!/usr/bin/env bash
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../../scripts/fetch-cloud-forms.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fails=0
CT_LOG="$TMP/ct.log"
export CT_LOG
ok_(){ printf '  ok   %s\n' "$1"; }
bad(){ printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }

mkdir -p "$TMP/bin" "$TMP/cloud/clinical_forms"
printf '{"name":"Cloud form","defaultLocale":"en","controls":[]}\n' > "$TMP/cloud/clinical_forms/form-uuid.json"

cat > "$TMP/bin/ssh" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
  *"docker ps"*)
    printf 'cloud-openmrs\ncloud-mysql\n'
    ;;
  *"mysqldump"*person_attribute_type*)
    cat <<'SQL'
INSERT INTO `person_attribute_type` (`person_attribute_type_id`,`name`,`description`,`format`,`foreign_key`,`searchable`,`sort_weight`,`retired`,`uuid`) VALUES (470,'Primary Number','', 'org.openmrs.PersonAttributeType',NULL,0,0,0,'cloud-attribute-uuid');
SQL
    ;;
  *"mysqldump"*)
    cat <<'SQL'
INSERT INTO `form` (`form_id`,`name`,`version`,`uuid`,`published`,`retired`,`date_created`,`date_changed`) VALUES (470,'Cloud form',1,'1d118a88-a955-4436-a48d-17dcc02b68b3',1,0,'2020-01-01','2020-01-01');
INSERT INTO `form_resource` (`form_resource_id`,`form_id`,`name`,`value_reference`,`datatype`,`uuid`) VALUES (490,470,'JSON','/home/bahmni/clinical_forms/form-uuid.json','org.openmrs.module.form.resource.FormResource','8d3db4f8-8a66-4eaa-8a68-789c4603b972');
SQL
    ;;
  *"person_attribute_type_id, name, uuid"*)
    cat >/dev/null
    printf 'person_attribute_type_id\tname\tuuid\tformat\tforeign_key\tretired\n'
    printf '470\tPrimary Number\tcloud-attribute-uuid\torg.openmrs.PersonAttributeType\t\\N\t0\n'
    ;;
  *"mysql -uroot -B openmrs"*)
    sql="$(cat)"
    case "$sql" in
      *"person_attribute_type_id, name, uuid"*)
        printf 'person_attribute_type_id\tname\tuuid\tformat\tforeign_key\tretired\n'
        printf '470\tPrimary Number\tcloud-attribute-uuid\torg.openmrs.PersonAttributeType\t\\N\t0\n'
        ;;
      *)
        printf 'form_id\tname\tversion\tuuid\tpublished\tretired\tdate_created\tdate_changed\tform_resource_id\tresource_name\tvalue_reference\tdatatype\tresource_uuid\n'
        printf '470\tCloud form\t1\t1d118a88-a955-4436-a48d-17dcc02b68b3\t1\t0\t2020-01-01\t2020-01-01\t490\tJSON\t/home/bahmni/clinical_forms/form-uuid.json\torg.openmrs.module.form.resource.FormResource\t8d3db4f8-8a66-4eaa-8a68-789c4603b972\n'
        ;;
    esac
    ;;
  *"docker cp"*)
    tar -C "$CLOUD_FIXTURE" -cf - clinical_forms
    ;;
  *)
    echo "unexpected ssh request: $*" >&2
    exit 2
    ;;
esac
MOCK

cat > "$TMP/bin/podman" <<'MOCK'
#!/usr/bin/env bash
sql="$(cat)"
printf '%s\n' "$sql" >> "$CT_LOG"
if printf '%s' "$sql" | grep -q 'group_concat'; then
  case "$sql" in
    *"table_name='person_attribute_type'"*) printf '`person_attribute_type_id`,`name`,`description`,`format`,`foreign_key`,`searchable`,`sort_weight`,`retired`,`uuid`\n' ;;
    *"table_name='form_resource'"*) printf '`form_resource_id`,`form_id`,`name`,`value_reference`,`datatype`,`uuid`\n' ;;
    *) printf '`form_id`,`name`,`version`,`uuid`,`published`,`retired`,`date_created`,`date_changed`\n' ;;
  esac
elif printf '%s' "$sql" | grep -q "select f.form_id"; then
  printf 'form_id\tname\tversion\tuuid\tpublished\tretired\tdate_created\tdate_changed\tform_resource_id\tresource_name\tvalue_reference\tdatatype\tresource_uuid\n'
  printf '470\tClinic form\t1\t620314e3-96b0-4abc-b47a-129f88e18c87\t1\t0\t2020-01-01\t2020-01-01\t490\tJSON\t/home/bahmni/clinical_forms/form-uuid.json\torg.openmrs.module.form.resource.FormResource\t393389b5-0f0c-440f-b73f-d4ce2f03bd92\n'
elif printf '%s' "$sql" | grep -q "person_attribute_type_id, name, uuid"; then
  printf 'person_attribute_type_id\tname\tuuid\tformat\tforeign_key\tretired\n'
  printf '470\tPrimary Number\tclinic-old-uuid\torg.openmrs.PersonAttributeType\t\\N\t0\n'
elif printf '%s' "$sql" | grep -q "select 'person_attribute_type uuid'"; then
  case "${CONFLICT_MODE:-same-id}" in
    different-id) printf 'form\t470\t1d118a88-a955-4436-a48d-17dcc02b68b3\t471\t1d118a88-a955-4436-a48d-17dcc02b68b3\n' ;;
    attribute-different-id) printf 'person_attribute_type uuid\t470\tcloud-attribute-uuid\t471\tcloud-attribute-uuid\n' ;;
  esac
elif printf '%s' "$sql" | grep -q "select 'form', c.form_id"; then
  if [ "${CONFLICT_MODE:-same-id}" = different-id ]; then
    printf 'form\t470\t1d118a88-a955-4436-a48d-17dcc02b68b3\t471\t1d118a88-a955-4436-a48d-17dcc02b68b3\n'
  fi
elif printf '%s' "$sql" | grep -q 'START TRANSACTION'; then
  printf '0\n2\n0\n2\n0\n2\n'
else
  echo "unexpected local SQL: $sql" >&2
  exit 2
fi
MOCK
chmod +x "$TMP/bin/ssh" "$TMP/bin/podman"

make_node(){
  local node="$1"
  mkdir -p "$node/forms" "$node/scripts"
  printf 'REMOTE_KAFKA_BOOTSTRAP_SERVERS=hub.invalid:9092\nFORMS_DIR=%s/forms\nFORMS_READ_ONLY=false\nCOMPOSE_PROJECT_NAME=test\n' "$node" > "$node/.env"
  printf 'my_root(){ "$CT" "$@"; }\n' > "$node/scripts/db.sh"
}
run_apply(){
  local node="$1" out="$2" mode="$3"
  env PATH="$TMP/bin:$PATH" CT="$TMP/bin/podman" CLINIC_DIR="$node" \
    CLOUD_FIXTURE="$TMP/cloud" CT_LOG="$TMP/ct.log" CONFLICT_MODE="$mode" \
    bash "$SCRIPT" --apply --openmrs cloud-openmrs --mysql cloud-mysql --out "$out" 2>&1
}

NODE="$TMP/node"; make_node "$NODE"
out="$(run_apply "$NODE" "$TMP/out" same-id)"; rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s' "$out" | grep -q 'cloud is authoritative' \
  && [ -f "$NODE/forms/form-uuid.json" ] \
  && grep -q 'INSERT INTO person_attribute_type' "$CT_LOG"; then
  ok_ "cloud form rows and person attribute types replace clinic rows at matching IDs"
else
  bad "same-ID conflict: rc=$rc out=$out"
fi

NODE="$TMP/relocated"; make_node "$NODE"
printf 'keep\n' > "$NODE/forms/local-only.json"
: > "$TMP/ct.log"
out="$(run_apply "$NODE" "$TMP/out-relocated" different-id)"; rc=$?
if [ "$rc" -ne 0 ] \
  && printf '%s' "$out" | grep -q 'different clinic ID' \
  && [ "$(cat "$NODE/forms/local-only.json")" = keep ] \
  && [ ! -e "$NODE/forms/form-uuid.json" ] \
  && ! grep -q 'START TRANSACTION' "$CT_LOG"; then
  ok_ "a hub UUID at another clinic ID stops before files or database writes"
else
  bad "different-ID conflict: rc=$rc out=$out"
fi

NODE="$TMP/attribute-relocated"; make_node "$NODE"
printf 'keep\n' > "$NODE/forms/local-only.json"
: > "$TMP/ct.log"
out="$(run_apply "$NODE" "$TMP/out-attribute-relocated" attribute-different-id)"; rc=$?
if [ "$rc" -ne 0 ] \
  && printf '%s' "$out" | grep -q 'person_attribute_type UUID/name' \
  && [ "$(cat "$NODE/forms/local-only.json")" = keep ] \
  && [ ! -e "$NODE/forms/form-uuid.json" ] \
  && ! grep -q 'START TRANSACTION' "$CT_LOG"; then
  ok_ "a person attribute type UUID at another clinic ID stops before files or database writes"
else
  bad "person_attribute_type different-ID conflict: rc=$rc out=$out"
fi

exit "$fails"
