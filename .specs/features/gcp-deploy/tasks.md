# Tasks: gcp-deploy (Shinobi NVR on GCP)

<!-- This file is owned by the tasks-agent. Do not edit manually during SDD workflow. -->

## Overview

11 top-level tasks (10 always-executed + 1 clearly-marked CONTINGENT fallback). The build produces
a clean, self-consistent Terraform root module (`terraform/infra/`) that provisions a dedicated
COS `shinobi-vm` on the existing IT-managed `your-vpc`/`your-subnet` (by data-source reference only),
a startup-script-delivered docker-compose stack (Shinobi + Caddy) with SQLite persisted on the COS
stateful disk, per-secret least-privilege Secret Manager access, a deploy/migration runbook, and
migration helper scripts that preserve the existing group/monitor IDs.

Tasks are ordered by dependency: the module skeleton and its declared variables come first; the
resources that reference each other (data sources → SA/IAM → IP/firewall → startup-script template
→ instance) follow in the order their dependencies allow; runbook, camera verification, and
migration close out the build. Task 10 (Tailscale sidecar) is executed **only if** the Task 9 RTSP
probe fails — see the note under that task.

> **Flag for the orchestrator (contingent fallback):** Task 10 is a **pre-authorized contingent
> fallback** per the amended FR-7.3 and design decision D-G (and components C3/C7). The default path
> to the lab camera is the VPC IT-managed gateway (no sidecar); Task 10 adds a Tailscale sidecar
> **only if** the Task 9 camera-reachability probe fails (the FR-7.1 route-existence check for
> `10.0.0.0/24` OR the FR-7.2 RTSP TCP probe to `10.0.0.10:554` does not pass). Because
> FR-7.3, C3, C7, and D-G already authorize this fallback, **no further requirements or design
> amendment is needed** to execute Task 10 — it simply runs when the probe fails and is skipped when
> the probe passes.

---

## Task 1: Terraform module skeleton (versions, variables, provider, outputs stub)
- [ ] 1. Terraform module skeleton (versions, variables, provider, outputs stub)

**Description:** Create the clean, self-consistent root module at `terraform/infra/`. Author
`versions.tf` (terraform ≥ 1.5, `hashicorp/google` ~> 5.0 pins), `variables.tf` declaring **every**
variable from the design's `variables.tf` table (no undeclared/drift variables), the `provider
"google"` block plus required-API enables in `main.tf`, an `outputs.tf` stub, and a committed
`terraform.tfvars.example` carrying no secret values. Ensure `.gitignore` excludes
`terraform.tfvars` and local state. This establishes the "clean HCL, no reference drift" foundation that
all later resource tasks build on.

**Sub-tasks:**
- [ ] 1.1. Create `terraform/infra/versions.tf` with `required_version >= 1.5` and
  `required_providers { google = "hashicorp/google" ~> 5.0 }`.
- [ ] 1.2. Create `terraform/infra/variables.tf` declaring all variables from the design table:
  `project_id` (no default), `region`, `zone`, `machine_type`, `boot_image`, `boot_disk_size_gb`,
  `network_name`, `subnet_name`, `shinobi_hostname`, `shinobi_image_tag`, `admin_user`,
  `network_tag`, `app_source_cidrs`, `ssh_source_cidrs`, `enable_iap_ssh`, `enable_static_ip`,
  `secret_ids`, `camera_rtsp_host`, `camera_rtsp_port`, `lab_camera_cidr`, `vm_desired_status`,
  `labels` — with the fixed defaults shown in the design (project/region/zone = your-project
  / us-central1 / us-central1-a).
- [ ] 1.3. Create `terraform/infra/main.tf` with the `provider "google"` block (project/region/zone
  from vars) and `google_project_service` enables for compute, iam, secretmanager, logging, and iap
  (gated on `enable_iap_ssh`).
- [ ] 1.4. Create `terraform/infra/outputs.tf` as a stub (outputs populated by Task 7) and
  `terraform/infra/terraform.tfvars.example` with placeholder, secret-free values; confirm
  `.gitignore` excludes `terraform.tfvars` and `*.tfstate*`.
- [ ] 1.5. Write/update tests for this task: `terraform fmt -check`, `terraform init -backend=false`,
  and `terraform validate` pass; assert every variable used in later config is declared and
  `variables.tf` contains no undeclared or state-only drift; scan committed files (incl.
  `terraform.tfvars.example`) for zero hardcoded secret values.

**Requirements:** FR-1, FR-1.4, NFR-3, NFR-4, NFR-2
**Design Reference:** C1 (module layout + `variables.tf` table)
**Files:** `terraform/infra/versions.tf`, `terraform/infra/variables.tf`,
`terraform/infra/main.tf`, `terraform/infra/outputs.tf`,
`terraform/infra/terraform.tfvars.example`, `.gitignore`

---

## Task 2: Existing-network data sources (no managed network resources)
- [ ] 2. Existing-network data sources (no managed network resources)

**Description:** Add read-only `data` sources for the IT-managed network and subnet to `main.tf`.
Declare `data "google_compute_network" "vpc"` (name = `var.network_name`) and
`data "google_compute_subnetwork" "subnet"` (name = `var.subnet_name`, region = `var.region`).
This module must NOT contain any `google_compute_network` or `google_compute_subnetwork` managed
resource anywhere — the single most important divergence from the reference module (which conditionally
creates them). Downstream instance NIC config will reference these `self_link`s.

**Sub-tasks:**
- [ ] 2.1. Add the two `data` blocks to `terraform/infra/main.tf`.
- [ ] 2.2. Confirm no managed `google_compute_network`/`google_compute_subnetwork` resource exists
  anywhere in the module.
- [ ] 2.3. Write/update tests for this task: `terraform validate` passes; a plan/config assertion
  confirms the network/subnet appear only as `data` sources and that a `terraform plan` shows zero
  create/modify/destroy actions targeting `your-vpc` or `your-subnet`.

**Requirements:** FR-2, FR-2.1, FR-2.2, NFR-1
**Design Reference:** C2 (existing-network data sources)
**Files:** `terraform/infra/main.tf`

---

## Task 3: Service account + per-secret least-privilege IAM
- [ ] 3. Service account + per-secret least-privilege IAM

**Description:** Add the VM identity and its least-privilege bindings to `main.tf`. Create
`google_service_account.shinobi_vm_sa` (`account_id = "shinobi-vm-sa"`),
`google_secret_manager_secret_iam_member` with `for_each = toset(var.secret_ids)` granting
`roles/secretmanager.secretAccessor` on **each specific secret** (not a project-wide binding), and
`google_project_iam_member` for `roles/logging.logWriter`. Secrets themselves are created
out-of-band by the operator — Terraform manages only the IAM bindings that reference secret names,
so no secret value ever enters version control.

**Sub-tasks:**
- [ ] 3.1. Add `google_service_account.shinobi_vm_sa` to `main.tf`.
- [ ] 3.2. Add the per-secret `google_secret_manager_secret_iam_member` with
  `for_each = toset(var.secret_ids)` binding `roles/secretmanager.secretAccessor` on each of
  `shinobi-admin-password`, `shinobi-cron-key`, `shinobi-plugins-key`.
- [ ] 3.3. Add `google_project_iam_member` granting `roles/logging.logWriter` to the SA; confirm no
  broader roles are granted.
- [ ] 3.4. Write/update tests for this task: `terraform validate` passes; assert exactly the three
  per-secret accessor bindings plus `logWriter` exist and that no project-wide `secretAccessor` or
  other broad role is granted (least privilege); confirm no secret container resource / secret value
  is declared in HCL.

**Requirements:** FR-4.3, NFR-6, NFR-2
**Design Reference:** C4 (Secret Manager + least-privilege identity), D-B, D-C
**Files:** `terraform/infra/main.tf`

---

## Task 4: Static external IP + Shinobi-tagged firewall rules
- [ ] 4. Static external IP + Shinobi-tagged firewall rules

**Description:** Add networking edge resources to `main.tf`. Reserve
`google_compute_address.shinobi_ip` (name `shinobi-ip`, `lifecycle { prevent_destroy = true }`),
gated on `enable_static_ip`. Create `google_compute_firewall.shinobi_allow_http_https` (tcp 80/443,
`source_ranges = var.app_source_cidrs`, `target_tags = [var.network_tag]`) and the IAP SSH firewall
(`google_compute_firewall.shinobi_allow_iap_ssh`, tcp 22 from `35.235.240.0/20`, gated on
`enable_iap_ssh`) plus optional direct-SSH rule. All rules target the dedicated `shinobi` tag —
never reference's `reference` tag — and 8080 is never exposed externally.

**Sub-tasks:**
- [ ] 4.1. Add `google_compute_address.shinobi_ip` with `prevent_destroy`, gated on
  `enable_static_ip`.
- [ ] 4.2. Add `google_compute_firewall.shinobi_allow_http_https` (tcp 80/443, sources from
  `var.app_source_cidrs`, `target_tags = [var.network_tag]`).
- [ ] 4.3. Add `google_compute_firewall.shinobi_allow_iap_ssh` (count on `enable_iap_ssh`, tcp 22
  from `35.235.240.0/20`) and optional `shinobi_allow_ssh` for `var.ssh_source_cidrs`, all on the
  `shinobi` tag.
- [ ] 4.4. Write/update tests for this task: `terraform validate` passes; assert all firewall rules
  target `var.network_tag` (default `shinobi`) and never `reference`; assert only 80/443 (and 22 via IAP)
  ingress is opened and 8080 is not; assert the address carries `prevent_destroy`.

**Requirements:** FR-5.1, FR-5.2
**Design Reference:** C5 (networking: static IP, firewall), D-E
**Files:** `terraform/infra/main.tf`

---

## Task 5: Startup-script template core (dirs, secret fetch, env render, stack launch, resilience)
- [ ] 5. Startup-script template core (dirs, secret fetch, env render, stack launch, resilience)

**Description:** Author `templates/startup-script.sh.tftpl` (rendered via `templatefile()` into
instance metadata by Task 7). On every boot it must: create the working tree on the COS stateful
partition (`/var/shinobi/{config,videos,secrets}`, `secrets` mode `0700`); fetch the three secrets
via `docker run --rm google/cloud-sdk:slim gcloud secrets versions access latest` authenticated
through the VM metadata identity, writing each to a `0600` file; render `/var/shinobi/shinobi.env`
(`0600`, never committed) with `ADMIN_USER`, `ADMIN_PASSWORD`, `CRON_KEY`, `PLUGINS_KEY`,
`DB_TYPE=sqlite3`; and bring the stack up idempotently via the COS-portable
`docker run --rm docker/compose ... up -d` pattern so a reboot re-applies cleanly. No secret value
is ever written to a committed artifact.

**Sub-tasks:**
- [ ] 5.1. Create `terraform/infra/templates/startup-script.sh.tftpl` creating
  `/var/shinobi/{config,videos,secrets}` on the stateful partition with correct modes.
- [ ] 5.2. Implement the `fetch_secret` helper pulling `shinobi-admin-password`, `shinobi-cron-key`,
  `shinobi-plugins-key` to `0600` files under `/var/shinobi/secrets` via `google/cloud-sdk:slim`.
- [ ] 5.3. Render `/var/shinobi/shinobi.env` (`0600`) with `ADMIN_USER`, `ADMIN_PASSWORD`,
  `CRON_KEY`, `PLUGINS_KEY`, `DB_TYPE=sqlite3` from the fetched secrets and `${admin_user}` var.
- [ ] 5.4. Launch the stack idempotently (COS-portable compose runner) so reboots re-apply it
  cleanly (restart resilience).
- [ ] 5.5. Write/update tests for this task: `shellcheck`/`bash -n` on the rendered script (render
  the `.tftpl` with sample vars); assert the script fetches exactly the three secrets to `0600`
  files, sets `DB_TYPE=sqlite3`, writes no secret to any committed path, and the launch step is
  idempotent across reruns.

**Requirements:** FR-3, FR-3.3, FR-3.4, FR-4, FR-4.1, NFR-2, NFR-3
**Design Reference:** C3 (startup-script steps 1-5), C4 (boot-time secret fetch)
**Files:** `terraform/infra/templates/startup-script.sh.tftpl`

---

## Task 6: docker-compose stack (Shinobi SQLite + Caddy TLS) with persistent bind-mounts, pinned image
- [ ] 6. docker-compose stack (Shinobi SQLite + Caddy TLS) with persistent bind-mounts, pinned image

**Description:** Extend the startup-script template to render `/var/shinobi/docker-compose.yml` with
two services: **shinobi** (`shinobisystems/shinobi` with `DB_TYPE=sqlite3`, `env_file`
`/var/shinobi/shinobi.env`, `restart: always`, config bind-mount `/var/shinobi/config:/config` and
`/var/shinobi/videos:/home/Shinobi/videos`) and **caddy** (`caddy:2-alpine`, ports 80/443,
`restart: always`, `caddy reverse-proxy --from ${SHINOBI_HOSTNAME} --to shinobi:8080` for automatic
Let's Encrypt TLS). The SQLite DB, `super.json`, and `conf.json` live under `/var/shinobi/config`
on the stateful disk, bind-mounted so they survive container recreation and reboots. No MariaDB,
no Postgres, no Tailscale service. **Pin the Shinobi image by digest** (`shinobi_image_tag` set to a
resolved digest, not floating `:dev`) for reproducibility per Risk R4 / NFR-5.

**Sub-tasks:**
- [ ] 6.1. In `startup-script.sh.tftpl`, render `/var/shinobi/docker-compose.yml` with the
  `shinobi` service (`DB_TYPE=sqlite3`, `env_file`, `restart: always`).
- [ ] 6.2. Add the `caddy:2-alpine` service (ports 80/443, `restart: always`, reverse-proxy to
  `shinobi:8080` using `${SHINOBI_HOSTNAME}`) with `caddy_data`/`caddy_config` volumes.
- [ ] 6.3. Bind-mount `/var/shinobi/config:/config` and `/var/shinobi/videos:/home/Shinobi/videos`
  so the SQLite DB and JSON config persist on the stateful disk across container recreation.
- [ ] 6.4. Pin `shinobisystems/shinobi` by digest (set `shinobi_image_tag`
  default/`terraform.tfvars.example` to a resolved digest) per Risk R4; confirm no MariaDB/Postgres/
  Tailscale service is present.
- [ ] 6.5. Write/update tests for this task: render the compose file from the template and run
  `docker compose -f <rendered> config` to validate; assert `DB_TYPE=sqlite3`, both services carry
  `restart: always`, the config bind-mount is present, the Shinobi image is digest-pinned, only
  80/443 are published, and no MariaDB/Postgres/Tailscale service exists.

**Requirements:** FR-3.1, FR-3.2, FR-6, FR-6.1, FR-6.2, FR-7.3, NFR-3, NFR-5
**Design Reference:** C3 (services), C6 (SQLite persistence), Interfaces (compose shape), R4, D-D, D-G
**Files:** `terraform/infra/templates/startup-script.sh.tftpl`,
`terraform/infra/terraform.tfvars.example`

---

## Task 7: `shinobi-vm` COS instance + module outputs
- [ ] 7. `shinobi-vm` COS instance + module outputs

**Description:** Add `google_compute_instance.shinobi_vm` to `main.tf` and populate `outputs.tf`.
The instance: name `shinobi-vm`, machine `var.machine_type`, COS boot image (`var.boot_image`) with
explicit `boot_disk_size_gb`; `network_interface` referencing the Task 2 data-source `self_link`s
and the Task 4 static IP via `access_config.nat_ip`; `service_account` = the Task 3 SA with
minimal scopes; `tags = [var.network_tag]` (`["shinobi"]`, distinct from reference); metadata
`startup-script = templatefile(".../templates/startup-script.sh.tftpl", {...})` and
`google-logging-enabled = "true"`; `desired_status = var.vm_desired_status`; `labels`. This is a
separate instance from `reference-vm` (not co-located). Populate outputs: `external_ip`, `app_url`,
`ssh_command`, `startup_script_log_command`, `camera_check_command`.

**Sub-tasks:**
- [ ] 7.1. Add `google_compute_instance.shinobi_vm` (COS boot image, explicit `boot_disk_size_gb`,
  `machine_type`, `desired_status`, `labels`).
- [ ] 7.2. Wire `network_interface` to the Task 2 data-source `self_link`s and attach the Task 4
  static IP via `access_config.nat_ip`; apply `tags = [var.network_tag]`.
- [ ] 7.3. Attach the Task 3 service account with least-privilege scopes; set metadata
  `startup-script = templatefile(...)` (passing project_id, admin_user, hostname, image tag, camera
  host/port) and `google-logging-enabled = "true"`.
- [ ] 7.4. Populate `outputs.tf`: `external_ip`, `app_url` (`https://${var.shinobi_hostname}`),
  `ssh_command` (IAP tunnel), `startup_script_log_command`, `camera_check_command` (RTSP probe
  one-liner).
- [ ] 7.5. Write/update tests for this task: `terraform validate` + full `terraform plan` (with
  example tfvars) review; assert the instance is COS with an explicit declared disk size, carries
  only the `shinobi` tag, uses the data-source network (no managed net resource), binds the static
  IP and the shinobi SA, references the startup-script via `templatefile`, and that all five outputs
  resolve; confirm it is distinct from any `reference-vm`.

**Requirements:** FR-1, FR-1.1, FR-1.2, FR-1.3, FR-3.3, NFR-3, NFR-4
**Design Reference:** C1 (instance), C6 (disk/persistence), Interfaces (outputs)
**Files:** `terraform/infra/main.tf`, `terraform/infra/outputs.tf`

---

## Task 8: Deploy runbook (README) — ADC, out-of-band secrets, apply, manual DNS, teardown
- [ ] 8. Deploy runbook (README) — ADC, out-of-band secrets, apply, manual DNS, teardown

**Description:** Author `README.md` documenting the full reproducible deploy with no undocumented
manual VM actions: (1) prerequisites — `gcloud` + ADC login for `your-project`; (2)
out-of-band creation of the three Secret Manager secrets (`shinobi-admin-password`,
`shinobi-cron-key`, `shinobi-plugins-key`) via `gcloud`, with a distinct GCP admin password (never
the local hardcoded one); (3) `terraform init && terraform apply`; (4) the manual DNS A-record
procedure (`A shinobi.example.org → external_ip` from outputs), explicitly
stating DNS automation is out of scope for v1; (5) IAP SSH access and startup-log tailing; (6)
teardown order. This is the deploy half of the runbook; camera verification (Task 9) and migration
(Task 11) add their own sections.

**Sub-tasks:**
- [ ] 8.1. Write the prerequisites + ADC section and the out-of-band secret-creation commands
  (values entered interactively, never committed; distinct GCP admin password).
- [ ] 8.2. Document `terraform init`/`plan`/`apply` and how to read the outputs.
- [ ] 8.3. Document the manual DNS A-record procedure (hostname → `external_ip`) and note DNS
  automation is out of scope for v1.
- [ ] 8.4. Document IAP SSH, startup-log tailing, and the teardown procedure.
- [ ] 8.5. Write/update tests for this task: markdown lint/link check on `README.md`; assert the
  runbook contains ordered sections for ADC, out-of-band secret creation, apply, DNS A-record
  (hostname + IP source), and teardown; scan the README for zero hardcoded secret values.

**Requirements:** FR-5.3, FR-4.1, FR-4.2, NFR-5, NFR-2
**Design Reference:** C1 (runbook), C5 (DNS procedure), Flow A
**Files:** `README.md`

---

## Task 9: Camera reachability verification (route existence + RTSP TCP probe)
- [ ] 9. Camera reachability verification (route existence + RTSP TCP probe)

**Description:** Add an explicit two-stage camera-reachability verification to the runbook and
scripts — reachability is confirmed, not assumed (Risk R1 / D3). **(a) Route-existence check:** a
documented step runs `gcloud compute routes list --project your-project
--filter="network:your-vpc"` and confirms a route whose `destRange` covers `var.lab_camera_cidr`
(`10.0.0.0/24`) with a next hop being the IT-managed gateway; if absent, halt and request IT to
add the route (blocking). **(b) RTSP TCP probe:** from `shinobi-vm` (via the startup-script log and
a manual IAP-SSH one-liner / the `camera_check_command` output) run
`timeout 5 bash -c '</dev/tcp/${camera_rtsp_host}/${camera_rtsp_port}' && echo REACHABLE` against
`10.0.0.10:554`; a failure is surfaced as a blocking issue. Wire the probe into the
startup-script (logged at boot) and add the verification section to `README.md`.

**Sub-tasks:**
- [ ] 9.1. Add the route-existence check step to `README.md` (the `gcloud compute routes list`
  command, the `destRange` coverage/next-hop criterion, and the blocking "request IT" fallback).
- [ ] 9.2. Add the RTSP TCP probe to `startup-script.sh.tftpl` (logged at boot) and document the
  manual IAP-SSH probe / `camera_check_command` in `README.md`; surface failure as blocking.
- [ ] 9.3. Confirm no Tailscale/VPN sidecar is present in the default stack (FR-7.3) and that
  reachability relies solely on the existing VPC route.
- [ ] 9.4. Write/update tests for this task: `shellcheck`/`bash -n` on the probe; render the
  startup-script and assert it contains the RTSP probe against `10.0.0.10:554` and logs
  REACHABLE/failure; assert `README.md` documents both the route-existence check (for
  `10.0.0.0/24`) and the RTSP probe as blocking gates; assert no Tailscale service exists.

**Requirements:** FR-7, FR-7.1, FR-7.2, FR-7.3, NFR-5
**Design Reference:** C7 (two-stage verification), Flow B, R1
**Files:** `terraform/infra/templates/startup-script.sh.tftpl`, `README.md`

---

## Task 10: [CONTINGENT — execute ONLY IF Task 9 RTSP probe fails] Tailscale sidecar for camera reachability
- [ ] 10. [CONTINGENT] Tailscale sidecar for camera reachability

> **CONTINGENT / CONDITIONAL TASK — DO NOT EXECUTE BY DEFAULT.** Execute this task only if the
> Task 9 route-existence check or RTSP probe **fails** (i.e., the direct VPC route to
> `10.0.0.0/24` does not exist / `10.0.0.10:554` is unreachable). If Task 9 passes, skip this
> task entirely. This task is a **pre-authorized contingent fallback**: the amended FR-7.3 and
> design decision D-G (with components C3/C7) explicitly permit adding a Tailscale sidecar when the
> Task 9 camera-reachability probe fails, so **no requirements or design amendment is required** to
> execute it — it is authorized as written and simply runs on probe failure. It exists as a
> pre-planned fallback because recon shows reference reaches the lab network via Tailscale and a direct
> VPC route is not guaranteed (Risk R1).

**Description:** IF triggered: add a Tailscale sidecar container to the docker-compose stack mirroring
the reference Tailscale pattern, so `shinobi-vm` reaches the lab camera over the tailnet instead of the
(absent) direct VPC route. Add a `TS_AUTHKEY` secret sourced from Secret Manager (out-of-band,
per-secret IAM binding, never committed), fetch it in the startup-script alongside the existing
three secrets, run the `tailscale/tailscale` service with the appropriate routing so Shinobi can
reach `10.0.0.10:554`, and re-run the Task 9 RTSP probe to confirm reachability through the
tunnel.

**Sub-tasks:**
- [ ] 10.1. Add a `TS_AUTHKEY` entry to `var.secret_ids` (per-secret IAM binding reused from Task 3)
  and document its out-of-band creation in `README.md`; never commit the key.
- [ ] 10.2. Add the `tailscale/tailscale` sidecar service to the rendered `docker-compose.yml` in
  `startup-script.sh.tftpl`, fetch `TS_AUTHKEY` in the secret-fetch step, and route Shinobi's camera
  traffic through the tailnet (mirroring the reference pattern).
- [ ] 10.3. Re-run the RTSP probe (Task 9) through the tunnel and confirm `10.0.0.10:554` is
  REACHABLE.
- [ ] 10.4. Write/update tests for this task: render the compose file and assert the Tailscale
  service is present with `TS_AUTHKEY` sourced from Secret Manager (not committed); `terraform
  validate` passes with the added secret binding; the RTSP probe reports REACHABLE through the
  tunnel.

**Requirements:** FR-7.3 (contingent Tailscale fallback authorized on Task 9 probe failure), FR-7,
NFR-2, NFR-6 (Secret-Manager-sourced auth key)
**Design Reference:** C3, C7, D-G (authorized contingent fallback), R1
**Files:** `terraform/infra/templates/startup-script.sh.tftpl`, `terraform/infra/main.tf`,
`terraform/infra/variables.tf`, `README.md`

---

## Task 11: Migration helper scripts + runbook (export inside live local container, sanitize, import, reset)
- [ ] 11. Migration helper scripts + runbook (export inside live local container, sanitize, import, reset)

**Description:** Author `migration/export-local-config.sh`, `migration/import-to-gcp.sh`, and the
migration section of `README.md` for the one-time config/DB migration that preserves existing IDs.
**Export (FR-8.1):** `docker compose up -d shinobi` locally (the currently-stopped container), then
`docker exec ... find` to discover the actual in-container Shinobi config path (Risk R3) and
`docker cp` the live `super.json`, `conf.json`, and SQLite DB **from inside the running container**
(the host `./config` bind-mount is empty per D1 — do not copy it). **Sanitize (FR-8.4):** strip the
local hardcoded admin password (supplied at runtime via `$LOCAL_ADMIN_PASSWORD`, never committed) and the `changeme`
`CRON_KEY`/`PLUGINS_KEY` from the exported artifacts before any commit. **Import (FR-8.3):** SCP the
sanitized artifacts into `/var/shinobi/config` on `shinobi-vm` via IAP and restart the Shinobi
container. **Preserve IDs (FR-8.2):** no start-fresh path — a post-import check queries the GCP
instance and confirms group `<group-id>` and monitors `<monitor-id-1>`, `<monitor-id-2>`, `<monitor-id-3>`,
`<monitor-id-4>` are present and reference the camera. **Reset password (Risk R2):** after import, reset
the Shinobi admin account password to the Secret-Manager-sourced value (credential precedence) and
verify login.

**Sub-tasks:**
- [ ] 11.1. Write `migration/export-local-config.sh`: start the local container, discover the
  in-container config path via `docker exec ... find`, and `docker cp` `super.json`/`conf.json`/
  SQLite DB out from inside the running container (not the empty host `./config`).
- [ ] 11.2. Add a sanitize step (in the export script and documented in README) that strips the
  local hardcoded admin password and `changeme` CRON/PLUGINS keys from the exported artifacts so no
  plaintext credential is committed.
- [ ] 11.3. Write `migration/import-to-gcp.sh`: SCP sanitized artifacts to `/var/shinobi/config` on
  `shinobi-vm` via IAP and restart the Shinobi container.
- [ ] 11.4. Add the post-import ID-preservation check (query the GCP instance for group `<group-id>`
  and the four monitor IDs) and the R2 admin-password reset to the Secret-Manager value + login
  verification; document the full migration flow in `README.md`.
- [ ] 11.5. Write/update tests for this task: `shellcheck`/`bash -n` on both scripts; assert the
  export reads from inside the running container (not host `./config`), the sanitize step removes
  the known local password and `changeme` keys (grep the outputs for zero occurrences), the import
  targets `/var/shinobi/config`, and the verification checks assert the exact group/monitor IDs are
  preserved and the admin password is reset from Secret Manager.

**Requirements:** FR-8, FR-8.1, FR-8.2, FR-8.3, FR-8.4, FR-4.2, NFR-2, NFR-5
**Design Reference:** C8 (migration), Flow C, R2, R3, D1
**Files:** `migration/export-local-config.sh`, `migration/import-to-gcp.sh`, `README.md`

---

## Requirement Coverage

| Requirement | Task(s) |
|-------------|---------|
| FR-1        | Task 1, Task 7 |
| FR-1.1      | Task 7 |
| FR-1.2      | Task 7 |
| FR-1.3      | Task 7 |
| FR-1.4      | Task 1 |
| FR-2        | Task 2 |
| FR-2.1      | Task 2 |
| FR-2.2      | Task 2 |
| FR-3        | Task 5 |
| FR-3.1      | Task 6 |
| FR-3.2      | Task 6 |
| FR-3.3      | Task 5, Task 7 |
| FR-3.4      | Task 5 |
| FR-4        | Task 5 |
| FR-4.1      | Task 5, Task 8 |
| FR-4.2      | Task 8, Task 11 |
| FR-4.3      | Task 3 |
| FR-5        | Task 4, Task 8 (covered via children FR-5.1/FR-5.2 in Task 4, FR-5.3 in Task 8) |
| FR-5.1      | Task 4 |
| FR-5.2      | Task 4 |
| FR-5.3      | Task 8 |
| FR-6        | Task 6 |
| FR-6.1      | Task 6 |
| FR-6.2      | Task 6 |
| FR-7        | Task 9 (Task 10 = contingent fallback) |
| FR-7.1      | Task 9 |
| FR-7.2      | Task 9 |
| FR-7.3      | Task 6, Task 9 (default: no sidecar); Task 10 = authorized contingent fallback |
| FR-8        | Task 11 |
| FR-8.1      | Task 11 |
| FR-8.2      | Task 11 |
| FR-8.3      | Task 11 |
| FR-8.4      | Task 11 |
| NFR-1       | Task 2 |
| NFR-2       | Task 1, Task 3, Task 5, Task 8, Task 11 |
| NFR-3       | Task 1, Task 5, Task 6, Task 7 |
| NFR-4       | Task 1, Task 7 |
| NFR-5       | Task 6, Task 8, Task 9, Task 11 |
| NFR-6       | Task 3 |

Every FR/NFR is covered by at least one always-executed task; every task references at least one
requirement and at least one design component (C1-C8). Task 10 is the only conditional task and is
clearly marked CONTINGENT — it is a pre-authorized contingent fallback for a failed camera route
(Risk R1) that runs only when the Task 9 probe fails. Because the amended FR-7.3 and design
decision D-G (with C3/C7) already authorize it, no requirements/design amendment is required before
execution.
