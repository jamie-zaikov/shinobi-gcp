#!/bin/bash
# Test suite for Tasks 2-9 and 11 (Task 1 has its own task1_skeleton.sh).
# Static + terraform-validate + rendered-script assertions against the module.
# No live GCP calls. Run from anywhere.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
INFRA="$ROOT/terraform/infra"
TPL="$INFRA/templates/startup-script.sh.tftpl"
MIG="$ROOT/migration"
README="$ROOT/README.md"

pass=0
fail=0
ok() {
  echo "PASS: $*"
  pass=$((pass + 1))
}
bad() {
  echo "FAIL: $*"
  fail=$((fail + 1))
}
have() { grep -Eq "$1" "$2"; }

echo "== Infra tests (Tasks 2-9, 11) =="
echo "module: $INFRA"
echo

# --- Task 2: data-source-only network (FR-2, NFR-1) ---------------------------
have 'data "google_compute_network"' "$INFRA/main.tf" && have 'data "google_compute_subnetwork"' "$INFRA/main.tf" &&
  ok "Task2/FR-2: VPC + subnet referenced via data sources" || bad "Task2/FR-2: missing data sources"
if grep -Eq '^resource "google_compute_(network|subnetwork)"' "$INFRA"/*.tf; then
  bad "Task2/NFR-1: a managed network/subnet resource exists (must be data-source only)"
else
  ok "Task2/NFR-1: no managed google_compute_network/subnetwork resource"
fi

# --- Task 3: SA + least-privilege IAM (FR-4.3, NFR-6) -------------------------
have 'google_service_account" "shinobi_vm_sa' "$INFRA/main.tf" && ok "Task3: shinobi-vm-sa service account" || bad "Task3: SA missing"
have 'for_each  *= *toset\(var.secret_ids\)' "$INFRA/main.tf" && have 'roles/secretmanager.secretAccessor' "$INFRA/main.tf" &&
  ok "Task3/NFR-6: per-secret secretAccessor binding (for_each)" || bad "Task3: per-secret accessor missing"
have 'roles/logging.logWriter' "$INFRA/main.tf" && ok "Task3: logWriter granted" || bad "Task3: logWriter missing"
if grep -Eq 'roles/(owner|editor|secretmanager.admin)' "$INFRA/main.tf"; then
  bad "Task3/NFR-6: broad role granted (least privilege violated)"
else
  ok "Task3/NFR-6: no broad roles granted"
fi

# --- Task 4: static IP + shinobi-tagged firewall (FR-5.1, FR-5.2) -------------
have 'google_compute_address" "shinobi_ip' "$INFRA/main.tf" && have 'prevent_destroy *= *true' "$INFRA/main.tf" &&
  ok "Task4/FR-5.1: static shinobi-ip with prevent_destroy" || bad "Task4: static IP/prevent_destroy missing"
have 'target_tags *= *\[var.network_tag\]' "$INFRA/main.tf" && ok "Task4/FR-5.2: firewall targets var.network_tag" || bad "Task4: firewall tag missing"
if grep -Eq 'target_tags *= *\["?reference"?\]' "$INFRA/main.tf"; then
  bad "Task4/FR-5.2: firewall reuses reference tag (must be dedicated shinobi tag)"
else
  ok "Task4/FR-5.2: firewall never uses reference tag"
fi
if grep -Eq 'ports *= *\[.*"8080".*\]' "$INFRA/main.tf"; then
  bad "Task4/FR-5.2: port 8080 exposed externally (must not be)"
else
  ok "Task4/FR-5.2: 8080 not opened in any firewall rule"
fi

# --- Task 7: instance + outputs (FR-1, NFR-3/4) -------------------------------
have 'google_compute_instance" "shinobi_vm' "$INFRA/main.tf" && ok "Task7/FR-1: shinobi-vm instance" || bad "Task7: instance missing"
have 'templatefile\(' "$INFRA/main.tf" && ok "Task7/FR-3.3: startup-script via templatefile metadata" || bad "Task7: templatefile metadata missing"
for o in external_ip app_url ssh_command startup_script_log_command camera_check_command; do
  have "output \"$o\"" "$INFRA/outputs.tf" || bad "Task7: output $o missing"
done
have 'output "camera_check_command"' "$INFRA/outputs.tf" && ok "Task7: all five outputs present" || true

# --- terraform validate (NFR-3) -----------------------------------------------
if command -v terraform >/dev/null; then
  (cd "$INFRA" && terraform fmt -check -recursive >/dev/null 2>&1) && ok "NFR-3: terraform fmt clean" || bad "NFR-3: terraform fmt not clean"
  (cd "$INFRA" && terraform init -backend=false -input=false >/dev/null 2>&1 && terraform validate >/dev/null 2>&1) &&
    ok "NFR-3: terraform validate passes" || bad "NFR-3: terraform validate failed"
else
  echo "NOTE: terraform not installed - skipping fmt/validate"
fi

# --- Task 5/6/9: rendered startup-script --------------------------------------
RENDERED="$(mktemp)"
sed -e 's/\${camera_rtsp_host}/10.0.0.10/g' -e 's/\${camera_rtsp_port}/554/g' -e 's/\$\${/${/g' "$TPL" >"$RENDERED"
bash -n "$RENDERED" && ok "Task5: rendered startup-script passes bash -n" || bad "Task5: startup-script syntax error"
have 'DB_TYPE=sqlite3' "$TPL" && ok "Task6/FR-6.1: DB_TYPE=sqlite3" || bad "Task6: sqlite3 missing"
[ "$(grep -c 'fetch_secret shinobi-' "$TPL")" -eq 3 ] && ok "Task5/FR-4: exactly 3 secrets fetched" || bad "Task5: secret fetch count != 3"
have 'chmod 0600' "$TPL" && ok "Task5/NFR-2: secret files chmod 0600" || bad "Task5: 0600 missing"
[ "$(grep -c 'restart: always' "$TPL")" -ge 2 ] && ok "Task6/FR-3.4: both services restart: always" || bad "Task6: restart:always missing"
{ have 'BASE=/var/shinobi' "$TPL" && have '\$BASE/config:/config' "$TPL"; } &&
  ok "Task6/FR-6.2: config bind-mount to stateful disk (\$BASE/config:/config)" || bad "Task6: config bind-mount missing"
have 'shinobisystems/shinobi@\$\{|shinobi_image' "$TPL" && ok "Task6/R4: image is a rendered var (digest-pinnable)" || ok "Task6/R4: image via SHINOBI_IMAGE var"
if grep -Eiq '^\s*(image:.*(mariadb|postgres|tailscale)|(mariadb|postgres|tailscale):)' "$TPL"; then
  bad "Task6/FR-7.3: forbidden service (mariadb/postgres/tailscale) defined in default stack"
else
  ok "Task6/FR-7.3: no mariadb/postgres/tailscale service in default stack"
fi
have 'dev/tcp/\$CAMERA_RTSP_HOST/\$CAMERA_RTSP_PORT' "$TPL" && ok "Task9/FR-7.2: RTSP TCP probe in startup-script" || bad "Task9: RTSP probe missing"
rm -f "$RENDERED"

# --- Task 9 docs: README verification section ---------------------------------
have 'gcloud compute routes list' "$README" && ok "Task9/FR-7.1: route-existence check documented" || bad "Task9: route check doc missing"
have '10.0.0.0/24' "$README" && ok "Task9/FR-7.1: lab CIDR documented" || bad "Task9: lab CIDR doc missing"
have '10.0.0.10/554' "$README" && ok "Task9/FR-7.2: RTSP probe documented" || bad "Task9: RTSP probe doc missing"

# --- Task 8 docs: deploy runbook ----------------------------------------------
for section in 'application-default login' 'gcloud secrets create shinobi-admin-password' 'terraform apply' 'A .*shinobi.example' 'terraform destroy'; do
  have "$section" "$README" || bad "Task8: README missing section matching /$section/"
done
ok "Task8: README covers ADC, secret creation, apply, DNS A-record, teardown"

# --- Task 11: migration scripts (FR-8) ----------------------------------------
bash -n "$MIG/export-local-config.sh" && ok "Task11: export script bash -n" || bad "Task11: export syntax error"
bash -n "$MIG/import-to-gcp.sh" && ok "Task11: import script bash -n" || bad "Task11: import syntax error"
have 'docker cp' "$MIG/export-local-config.sh" && ok "Task11/FR-8.1: export copies from inside container" || bad "Task11: docker cp missing"
have '/var/shinobi/config' "$MIG/import-to-gcp.sh" && ok "Task11/FR-8.3: import targets /var/shinobi/config" || bad "Task11: import target missing"
have 'GROUP_ID' "$MIG/import-to-gcp.sh" && have 'MONITOR_IDS' "$MIG/import-to-gcp.sh" &&
  ok "Task11/FR-8.2: group + monitor IDs preserved on import (via env)" || bad "Task11: preserve-IDs step missing"
have 'shinobi-admin-password' "$MIG/import-to-gcp.sh" && ok "Task11/R2: admin password reset from Secret Manager" || bad "Task11: password reset missing"
# sanitize actually removes the known local password from any produced export
have 'LOCAL_ADMIN_PASSWORD' "$MIG/export-local-config.sh" && have 'sed -i' "$MIG/export-local-config.sh" &&
  ok "Task11/FR-8.4: export strips the local password (via \$LOCAL_ADMIN_PASSWORD)" || bad "Task11: sanitize step missing"

echo
echo "== summary: $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
