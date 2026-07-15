# Design: gcp-deploy (Shinobi NVR on GCP)

<!-- This file is owned by the design-agent. Do not edit manually during SDD workflow. -->

## Overview

Deploy the Shinobi NVR to GCP by mirroring the proven reference Terraform route: a single
Container-Optimized OS (COS) Compute Engine VM named `shinobi-vm` that runs a two-service
docker-compose stack (Shinobi + Caddy) delivered entirely through the instance startup-script.
The module attaches the VM to the existing IT-managed `your-vpc` / `your-subnet` **by reference
only** (Terraform `data` sources — never managed resources), reserves a dedicated static IP,
opens only the ports Caddy needs behind a Shinobi-specific network tag, and grants the VM a
least-privilege service account that can read exactly three secrets from Secret Manager
(`shinobi-admin-password`, `shinobi-cron-key`, `shinobi-plugins-key`).

Shinobi keeps SQLite (`DB_TYPE=sqlite3`), with its config directory and database file bind-mounted
from the VM's persistent (stateful) disk so they survive container recreation and reboots. A
one-time migration runbook exports the live config and SQLite database from **inside** the
currently-stopped local container (the host `./config` bind-mount is empty — see D1), sanitizes the
hardcoded local admin password out, and imports the artifacts into `shinobi-vm` while preserving
the existing group `<group-id>` and monitors `<monitor-id-1>`, `<monitor-id-2>`, `<monitor-id-3>`, `<monitor-id-4>`.

The design deliberately authors **clean, self-consistent HCL** rather than copying the reference module's
known state/config drift (D2): every referenced variable is declared, and every resource lives in
the configuration. Camera reachability is treated as a **design-phase verification**, not an
assumption (D3): the camera `10.0.0.10` is outside `your-subnet` `10.1.0.0/24`, so a VPC route
to the lab range via the IT-managed gateway must be confirmed before the deploy can succeed.

Out of scope (deferred, per scope.md): MariaDB, recorded-video migration, video-storage
sizing/lifecycle beyond a basic disk, GCS remote backend, and automated DNS. A default
Tailscale/VPN sidecar is **not** a component of this design — the VPC IT-managed gateway is the
primary camera path — but a Tailscale sidecar is **not flatly out of scope**: it is permitted as a
contingent fallback if the camera-reachability probe fails (see FR-7.3, C7, and D-G).

---

## Architecture

### Components

#### C1 — Terraform `shinobi-vm` module (COS)
A single root Terraform module mirroring `reference/terraform/infra/` conventions but authored clean.
Proposed repository layout (rooted at `./`):

```
terraform/infra/
  versions.tf                     # terraform + google provider pins
  variables.tf                    # ALL variables declared (no drift)
  main.tf                         # provider, API enables, data sources, IP, firewall, SA, IAM, instance
  outputs.tf                      # external_ip, app_url, ssh_command, log + camera-check commands
  templates/
    startup-script.sh.tftpl       # rendered into instance metadata startup-script
  terraform.tfvars.example        # committed, no secret values
  terraform.tfvars                # gitignored real values (project, hostname, tags)
migration/
  export-local-config.sh          # runbook helper: export from the live local container (D1)
  import-to-gcp.sh                # runbook helper: push sanitized config/DB to shinobi-vm
README.md                         # deploy + migration + verification runbook
```

Design decision: the startup-script is a **`templatefile()`** artifact (`startup-script.sh.tftpl`)
rather than an inline heredoc in `main.tf`. This keeps `main.tf` readable and sidesteps the nested
Terraform-`$${}`/bash escaping that made the reference inline script fragile — a concrete "clean HCL"
improvement (FR-1.4, NFR-3). It is still delivered via instance metadata, satisfying FR-3.3.

Key `variables.tf` (every one declared; defaults shown where fixed by scope):

| Variable | Type | Default | Purpose |
|---|---|---|---|
| `project_id` | string | *(none)* | `your-project`; no default so plan fails fast (NFR-4). |
| `region` | string | `us-central1` | NFR-4. |
| `zone` | string | `us-central1-a` | NFR-4. |
| `machine_type` | string | `e2-medium` | Dedicated video I/O headroom; not co-located with reference (O2). |
| `boot_image` | string | `cos-cloud/cos-stable` | COS image family (FR-1.2). |
| `boot_disk_size_gb` | number | `30` | Declared disk size for OS + stack + SQLite (FR-1.3) — the exact var the reference module failed to declare. |
| `network_name` | string | `your-vpc` | Name resolved by data source (FR-2). |
| `subnet_name` | string | `your-subnet` | Name resolved by data source (FR-2). |
| `shinobi_hostname` | string | `shinobi.example.org` | Caddy TLS host + DNS target (FR-3.2, FR-5.3). |
| `shinobi_image_tag` | string | `dev` | Same image lineage as local `shinobisystems/shinobi:dev` (FR-3.1); recommend pinning a digest. |
| `admin_user` | string | `admin@example.org` | Non-secret account login; password comes from Secret Manager. |
| `network_tag` | string | `shinobi` | Dedicated firewall tag, NOT `reference` (FR-5.2). |
| `app_source_cidrs` | list(string) | `["0.0.0.0/0"]` | Sources allowed to 80/443 (FR-5.2). |
| `ssh_source_cidrs` | list(string) | `[]` | Optional direct SSH; prefer IAP. |
| `enable_iap_ssh` | bool | `true` | IAP SSH firewall + API. |
| `enable_static_ip` | bool | `true` | Reserve static IP (FR-5.1). |
| `secret_ids` | list(string) | `["shinobi-admin-password","shinobi-cron-key","shinobi-plugins-key"]` | Per-secret IAM bindings (FR-4.3, NFR-6). |
| `camera_rtsp_host` | string | `10.0.0.10` | Reachability check target (FR-7.2). |
| `camera_rtsp_port` | number | `554` | RTSP port (FR-7.2). |
| `lab_camera_cidr` | string | `10.0.0.0/24` | Route-existence verification target (FR-7.1). |
| `vm_desired_status` | string | `RUNNING` | Validated RUNNING/TERMINATED. |
| `labels` | map(string) | `{}` | Cost/monitoring labels. |

#### C2 — Existing-network data sources
`data "google_compute_network" "vpc"` (name = `var.network_name`) and
`data "google_compute_subnetwork" "subnet"` (name = `var.subnet_name`, region = `var.region`).
The instance's `network_interface` references `data...self_link` for both. **No**
`google_compute_network` or `google_compute_subnetwork` managed resource exists anywhere in the
module — this is the single most important divergence from the reference `main.tf`, which conditionally
*creates* them (FR-2, FR-2.1, FR-2.2, NFR-1).

#### C3 — VM startup-script + docker-compose stack
Rendered `startup-script.sh.tftpl` performs, on every boot:
1. Create working tree under the stateful partition: `/var/shinobi/{config,videos,secrets}`
   (`secrets` mode `0700`).
2. `docker pull google/cloud-sdk:slim` (COS ships no `gcloud`); fetch the three secrets to
   `0600` files via `gcloud secrets versions access latest` authenticated through the VM's
   metadata-server identity.
3. Render `/var/shinobi/shinobi.env` (`0600`, never committed) with `ADMIN_USER`,
   `ADMIN_PASSWORD`, `CRON_KEY`, `PLUGINS_KEY`, `DB_TYPE=sqlite3`.
4. Render `/var/shinobi/docker-compose.yml` (see Interfaces) with `restart: always` on both
   services (FR-3.4).
5. Bring the stack up via the COS-portable `docker run --rm docker/compose:latest up -d` pattern.
6. Run a logged camera reachability probe (C7).

Services: **shinobi** (`shinobisystems/shinobi:${shinobi_image_tag}`, `DB_TYPE=sqlite3`, port 8080
internal) and **caddy** (`caddy:2-alpine`, ports 80/443, `caddy reverse-proxy --from
${shinobi_hostname} --to shinobi:8080`) for automatic Let's Encrypt TLS (FR-3.1, FR-3.2, FR-6.1).
No Postgres and no MariaDB (FR-6.1).

A **Tailscale sidecar is NOT part of the default compose stack** — the default camera path is the
VPC IT-managed gateway, so the stack ships only `shinobi` + `caddy` (FR-7.3). The design does,
however, **accommodate adding a Tailscale sidecar as a contingent fallback** if the C7 / Task-9
camera-reachability probe fails (see C7, D-G). Mirroring the reference Tailscale pattern, that fallback
would slot in as an additional `tailscale` compose service appended to `docker-compose.yml`, with
the `shinobi` service joined to the tailnet (`network_mode: service:tailscale` or an equivalent
shared-namespace binding). Its auth key would be fetched at boot exactly like the existing secrets
— a new `shinobi-ts-authkey` secret added to `var.secret_ids` and read via the same least-privilege
`secretAccessor` path (C4) — so no auth key ever enters Terraform, compose, or committed config
(FR-4.1, FR-4.3, NFR-2, NFR-6). This service is activated **only** on probe failure and is
otherwise entirely absent from the rendered stack (FR-7.3).

#### C4 — Secret Manager + least-privilege identity
Secrets are created and populated **out-of-band** by the operator via `gcloud` (documented in the
runbook), so no secret value ever enters Terraform, compose, or committed config (FR-4.1, FR-4.2,
NFR-2). Terraform manages only:
- `google_service_account.shinobi_vm_sa` (`account_id = "shinobi-vm-sa"`).
- `google_secret_manager_secret_iam_member` with `for_each = toset(var.secret_ids)` granting
  `roles/secretmanager.secretAccessor` on **each specific secret** — per-secret least privilege,
  not a project-wide binding (FR-4.3, NFR-6).
- `google_project_iam_member` for `roles/logging.logWriter` (so `google-logging-enabled` startup
  logs reach Cloud Logging).
The startup-script (C3) reads the three secrets at boot and injects them into `shinobi.env`; they
flow into the container environment and never touch a committed file (FR-4.1, NFR-2).

#### C5 — Networking (static IP, firewall, DNS)
- `google_compute_address.shinobi_ip` (name `shinobi-ip`, `lifecycle { prevent_destroy = true }`),
  bound to the instance `access_config.nat_ip` (FR-5.1).
- `google_compute_firewall.shinobi_allow_http_https` — tcp 80/443, `source_ranges =
  var.app_source_cidrs`, `target_tags = [var.network_tag]` (`shinobi`) (FR-5.2). Only Caddy's
  ports are opened; 8080 is never exposed externally.
- `google_compute_firewall.shinobi_allow_iap_ssh` (count on `enable_iap_ssh`) — tcp 22 from
  `35.235.240.0/20`, same `shinobi` tag; optional `shinobi_allow_ssh` for direct CIDRs.
- The instance carries `tags = [var.network_tag]` = `["shinobi"]`, distinct from reference's `["reference"]`.
- DNS is a **manual A-record procedure** in the runbook: `A shinobi.example.org
  → <shinobi_ip>`; automation is explicitly out of scope for v1 (FR-5.3).

#### C6 — SQLite persistence on the VM
The COS boot disk's stateful partition (`/var`) is persistent across reboots and container
recreation. The stack bind-mounts `/var/shinobi/config` into the Shinobi container so `super.json`,
`conf.json`, and the SQLite database file live on persistent disk (FR-6.2). `/var/shinobi/videos`
is bind-mounted for recordings (basic disk only; sizing/lifecycle deferred). Because the disk is
declared with an explicit `boot_disk_size_gb` (FR-1.3), no undeclared-variable drift is introduced.

#### C7 — Camera reachability verification
Two-stage verification (D3, FR-7); its combined pass/fail result is also the **trigger** that
governs the contingent Tailscale fallback (FR-7.3, see C3 / D-G):
1. **Route existence (FR-7.1)** — a runbook step runs
   `gcloud compute routes list --project your-project --filter="network:your-vpc"` and confirms
   a route whose `destRange` covers `var.lab_camera_cidr` (`10.0.0.0/24`) with a next hop being
   the IT-managed gateway (VPN tunnel / interconnect / next-hop-ip). Because `10.0.0.10` is
   **outside** `your-subnet` `10.1.0.0/24`, this route is NOT implied by subnet membership.
2. **RTSP TCP reachability (FR-7.2)** — both the startup-script and a manual IAP-SSH step run
   `timeout 5 bash -c '</dev/tcp/${camera_rtsp_host}/${camera_rtsp_port}' && echo REACHABLE` against
   `10.0.0.10:554`; the result is surfaced in the startup log and to the operator.

The probe is considered **failed** if **either** check does not pass — no VPC route to
`10.0.0.0/24` via the IT gateway (FR-7.1), or the RTSP TCP probe to `10.0.0.10:554` does not
succeed (FR-7.2). A failure is **not a dead-end**: the runbook first surfaces it as a blocking
issue and requests IT to add/repair the VPC route (the preferred remediation via the primary
gateway path). If the IT-managed gateway path cannot be made to work, a failed probe additionally
**authorizes the contingent Tailscale fallback** — a Tailscale sidecar may then be added to the
`shinobi-vm` compose stack to reach the camera, as described in C3 and D-G. When the probe
**passes**, no sidecar is added and camera access relies solely on the existing VPC route (FR-7.3).

#### C8 — Config/DB migration (one-time runbook + helper scripts)
Per D1, the live config lives inside the stopped local container's writable layer, not in the empty
host `./config`. Procedure (`migration/export-local-config.sh`, `import-to-gcp.sh`, plus README):
1. **Export (FR-8.1):** `docker compose up -d shinobi` locally, then `docker exec`/`docker cp` the
   live `super.json`, `conf.json`, and the SQLite DB file **from inside the running container's
   actual Shinobi config path** (exact in-container paths discovered at migration time — see Risk
   R3). Do not copy the empty host `./config`.
2. **Sanitize (FR-8.4):** strip the local hardcoded admin password
   (supplied at runtime via `$LOCAL_ADMIN_PASSWORD`, never committed) and the `changeme` `CRON_KEY`/`PLUGINS_KEY` from the exported
   artifacts; the operational admin password is the distinct Secret-Manager value (FR-4). No
   plaintext credential is committed or carried into the imported config.
3. **Import (FR-8.3):** copy the sanitized `super.json`/`conf.json` and SQLite DB into
   `/var/shinobi/config` on `shinobi-vm` (via IAP SSH/SCP), then restart the Shinobi container so it
   loads them.
4. **Preserve IDs (FR-8.2):** the imported SQLite DB and config retain group `<group-id>` and
   monitors `<monitor-id-1>`, `<monitor-id-2>`, `<monitor-id-3>`, `<monitor-id-4>` unchanged — no start-fresh path
   is used; a post-import check queries the GCP instance for these IDs.

### Data Model

Not a relational schema change — this feature ships Shinobi's existing SQLite data as-is. Relevant
persisted entities on `shinobi-vm`:

| Entity | Location | Notes |
|---|---|---|
| Shinobi SQLite DB | `/var/shinobi/config/<shinobi db file>` (bind-mounted) | Carries migrated group + 4 monitors (FR-8.2). |
| `super.json` / `conf.json` | `/var/shinobi/config/` (bind-mounted) | Sanitized of local password (FR-8.4). |
| Recordings | `/var/shinobi/videos/` | Empty at v1; basic disk only (deferred sizing). |
| Secrets | `/var/shinobi/secrets/*` (`0600`) + `shinobi.env` (`0600`) | Runtime only; never committed (NFR-2). |

Secret Manager secrets (created out-of-band):

| Secret name | Consumed as | Requirement |
|---|---|---|
| `shinobi-admin-password` | `ADMIN_PASSWORD` env | FR-4, FR-8.4 |
| `shinobi-cron-key` | `CRON_KEY` env | FR-4 |
| `shinobi-plugins-key` | `PLUGINS_KEY` env | FR-4 |

### Interfaces

**Terraform outputs (`outputs.tf`):**
- `external_ip` — reserved static IP for the DNS A-record.
- `app_url` — `https://${var.shinobi_hostname}`.
- `ssh_command` — `gcloud compute ssh shinobi-vm --zone <zone> --tunnel-through-iap`.
- `startup_script_log_command` — tails the boot log.
- `camera_check_command` — IAP-SSH one-liner running the RTSP TCP probe (FR-7.2).

**Rendered `docker-compose.yml` (shape):**
```yaml
services:
  shinobi:
    image: shinobisystems/shinobi:${SHINOBI_IMAGE_TAG}
    restart: always
    env_file: [/var/shinobi/shinobi.env]   # ADMIN_*, CRON_KEY, PLUGINS_KEY, DB_TYPE=sqlite3
    volumes:
      - /var/shinobi/config:/config
      - /var/shinobi/videos:/home/Shinobi/videos
      - /etc/localtime:/etc/localtime:ro
  caddy:
    image: caddy:2-alpine
    restart: always
    ports: ["80:80", "443:443"]
    volumes: [caddy_data:/data, caddy_config:/config]
    command: caddy reverse-proxy --from ${SHINOBI_HOSTNAME} --to shinobi:8080
volumes: { caddy_data: {}, caddy_config: {} }
```

**Startup-script secret fetch (shape):**
```bash
fetch_secret() { docker run --rm --network host google/cloud-sdk:slim \
  gcloud secrets versions access latest --secret="$1" --project="$PROJECT_ID" > "$2"; chmod 0600 "$2"; }
fetch_secret shinobi-admin-password /var/shinobi/secrets/admin_password
fetch_secret shinobi-cron-key       /var/shinobi/secrets/cron_key
fetch_secret shinobi-plugins-key    /var/shinobi/secrets/plugins_key
```

---

## Requirement Traceability

| Requirement | Component(s) | Notes |
|---|---|---|
| FR-1 | C1 | `google_compute_instance "shinobi_vm"`, COS, project/region/zone fixed. |
| FR-1.1 | C1 | Distinct instance from `reference-vm`; own module and SA; not co-located (O2). |
| FR-1.2 | C1 | `boot_image = cos-cloud/cos-stable`. |
| FR-1.3 | C1, C6 | `boot_disk_size_gb` declared (default 30); sized for OS + stack + SQLite. |
| FR-1.4 | C1, C2 | Clean HCL: all vars declared, no state-only resources; `templatefile` script. |
| FR-2 | C2 | VM attaches to `your-vpc`/`your-subnet` via data sources. |
| FR-2.1 | C2 | `data "google_compute_network"` + `data "google_compute_subnetwork"`; no managed net resources. |
| FR-2.2 | C2 | Plan shows zero create/modify/destroy on VPC/subnet. |
| FR-3 | C3 | Startup-script launches compose stack (shinobi + caddy). |
| FR-3.1 | C3 | `shinobisystems/shinobi` image, `DB_TYPE=sqlite3`, port 8080. |
| FR-3.2 | C3, C5 | Caddy terminates TLS, reverse-proxies to shinobi:8080. |
| FR-3.3 | C1, C3 | Delivered via instance metadata startup-script; no manual container steps. |
| FR-3.4 | C3 | `restart: always` + startup-script re-runs on every boot. |
| FR-4 | C4, C3 | Three secrets fetched at boot, injected into container env. |
| FR-4.1 | C4 | Secrets referenced by name; no values in TF/compose/config. |
| FR-4.2 | C4, C8 | Local hardcoded password never committed; GCP password distinct, SM-only. |
| FR-4.3 | C4 | Per-secret `secretAccessor` bindings for the VM SA. |
| FR-5 | C5 | Static IP + firewall + documented DNS. |
| FR-5.1 | C5 | `google_compute_address.shinobi_ip`, `prevent_destroy`, bound to NIC. |
| FR-5.2 | C5 | Firewall on dedicated `shinobi` tag; only 80/443 ingress. |
| FR-5.3 | C5 | Manual A-record procedure in runbook; automation out of scope. |
| FR-6 | C6, C3 | SQLite persisted on VM-attached volume. |
| FR-6.1 | C3 | `DB_TYPE=sqlite3`; no MariaDB service/resource. |
| FR-6.2 | C6 | `/var/shinobi/config` (stateful) bind-mounted; survives recreation. |
| FR-7 | C7 | Camera reachability verified post-provision. |
| FR-7.1 | C7 | Route-existence check for `10.0.0.0/24` via IT gateway. |
| FR-7.2 | C7 | RTSP TCP probe to `10.0.0.10:554` from the VM; failure blocks. |
| FR-7.3 | C3, C7 | Default: no Tailscale/VPN service in the stack (camera reached via the VPC IT-managed gateway). A contingent Tailscale sidecar MAY be added to the `shinobi-vm` compose stack only if the C7/Task-9 reachability probe fails (FR-7.1 route check OR FR-7.2 RTSP TCP probe does not pass); auth key sourced from Secret Manager per NFR-2/NFR-6. Never a default component. |
| FR-8 | C8 | Migration runbook + helper scripts. |
| FR-8.1 | C8 | Export from inside the running local container (not empty host `./config`). |
| FR-8.2 | C8 | Group `<group-id>` + 4 monitor IDs preserved; verified post-import. |
| FR-8.3 | C8 | Import into `shinobi-vm`; monitors reference the camera and appear operational. |
| FR-8.4 | C8, C4 | Migrated config sanitized; operational credential from Secret Manager. |
| NFR-1 | C2 | Shared network immutable — read-only data sources only. |
| NFR-2 | C4, C8 | No secrets in version-controlled artifacts. |
| NFR-3 | C1, C3 | reference conventions mirrored; clean HCL, `terraform validate` passes. |
| NFR-4 | C1 | Project/region/zone fixed via variables. |
| NFR-5 | C1, C3, C8 | Fresh `apply` + runbook yields running, TLS, camera-connected instance. |
| NFR-6 | C4 | Least-privilege SA: per-secret accessor + logWriter only. |

No orphan requirements: every FR/NFR maps to at least one component, and every component (C1–C8)
traces to at least one requirement.

---

## Sequence Flows

### Flow A — Fresh provision + boot (FR-1..FR-6)
1. Operator creates the three Secret Manager secrets via `gcloud` (runbook, out-of-band).
2. `terraform init && terraform apply` → enables APIs; resolves `your-vpc`/`your-subnet` data
   sources; reserves `shinobi-ip`; creates firewall rules on the `shinobi` tag; creates the SA and
   per-secret IAM bindings; creates `shinobi-vm` with the rendered startup-script in metadata.
3. VM boots → startup-script creates `/var/shinobi/*`, fetches secrets, renders `shinobi.env` +
   `docker-compose.yml`, and starts the stack (`restart: always`).
4. Operator creates the DNS A-record → `shinobi_hostname → external_ip`.
5. Caddy completes the ACME HTTP-01 challenge on port 80 and serves HTTPS on 443, proxying to
   `shinobi:8080`.

### Flow B — Camera verification (FR-7)
1. Operator runs the route-existence check; if no route to `10.0.0.0/24` via the IT gateway
   exists, halt and request IT to add the route (blocking).
2. Startup-script and/or manual IAP-SSH probe opens TCP to `10.0.0.10:554`; REACHABLE →
   proceed; failure → blocking issue surfaced. If the IT-managed gateway path cannot be repaired,
   the failure authorizes the contingent Tailscale fallback (C3, D-G): add the `tailscale` sidecar
   to the stack, source its auth key from Secret Manager, and re-verify RTSP reachability.

### Flow C — Migration (FR-8)
1. Start the local Shinobi container; export live `super.json`/`conf.json` + SQLite DB from inside
   it.
2. Sanitize credentials out of the exported artifacts.
3. SCP the sanitized artifacts to `/var/shinobi/config` on `shinobi-vm` (via IAP).
4. Restart the Shinobi container; verify group `<group-id>` and the 4 monitor IDs are present and
   reference the camera.

### Flow D — Reboot resilience (FR-3.4)
VM restart → COS re-runs the startup-script → secrets re-fetched, compose re-applied idempotently;
`restart: always` returns both containers to running with no operator action; SQLite persists on
the stateful disk.

---

## Dependencies

- **GCP APIs:** compute, iam, secretmanager, (iap when `enable_iap_ssh`), logging.
- **Existing infra (referenced, never modified):** `your-vpc`, `your-subnet` in `your-project`.
- **Container images:** `shinobisystems/shinobi:${shinobi_image_tag}`, `caddy:2-alpine`,
  `google/cloud-sdk:slim`, `docker/compose:latest` (COS-portable runner).
- **Tooling:** Terraform ≥ 1.5, `hashicorp/google` ~> 5.0, `gcloud` CLI + ADC on the operator host.
- **External (human) dependency:** IT confirmation of a VPC route to the lab camera range — see
  Risk R1 / open item.

---

## Risks and Mitigations

- **R1 — Camera route may not exist (BLOCKING open item).** `10.0.0.10` is outside
  `your-subnet`; the IT-managed route to `10.0.0.0/24` is not guaranteed. Mitigation: explicit
  route-existence verification (C7) before declaring success; runbook halts and requests IT to add
  the route if absent. This must be resolved before the deploy can succeed (FR-7.1). If the
  IT-managed gateway path cannot be made to work, the contingent Tailscale fallback (C3, D-G)
  provides an alternate camera path (FR-7.3).
- **R2 — Shinobi credential precedence on import.** After importing the migrated SQLite DB, the
  account password hash in the DB may differ from the Secret-Manager `ADMIN_PASSWORD`. Mitigation:
  the runbook sets the operational password from Secret Manager as the source of truth and verifies
  login post-import; if the image does not reconcile env→account automatically, the runbook resets
  the account password via Shinobi's admin API/CLI. Flag for confirmation during implementation.
- **R3 — In-container Shinobi config paths unknown until export.** The empty host `./config`
  proves config is elsewhere in the image's writable layer. Mitigation: the export step discovers
  the actual paths inside the running container (`docker exec ... find`) rather than assuming a
  fixed location (FR-8.1); the GCP bind-mount target is aligned to the discovered path.
- **R4 — `:dev` image tag is a moving target.** Reproducibility (NFR-5) is weakened by an
  unpinned tag. Mitigation: `shinobi_image_tag` is a declared variable; recommend pinning to a
  digest/stable tag once validated.
- **R5 — Copying reference drift.** Mitigation: author from requirements, not by copying reference `main.tf`;
  `terraform validate` + a plan review confirm no undeclared vars and no state-only resources
  (FR-1.4, NFR-3).

---

## Design Decisions

- **D-A: `templatefile()` for the startup-script** instead of an inline heredoc. Chosen for
  readability and to avoid the Terraform/bash escaping hazards visible in the reference module; still
  delivered via metadata. Alternative (inline heredoc) rejected as error-prone.
- **D-B: Per-secret IAM bindings, not a project-wide accessor.** Chosen for least privilege
  (NFR-6); the VM can read only the three Shinobi secrets. Alternative (project-wide
  `secretAccessor`, as reference defaults to) rejected.
- **D-C: Secrets created out-of-band, not in Terraform.** Chosen so no secret value ever enters a
  version-controlled artifact (NFR-2); Terraform manages only IAM bindings that reference secret
  names. Alternative (TF-managed secret containers) rejected to keep the module value-free and
  mirror the reference runbook flow.
- **D-D: SQLite on the COS stateful `/var` partition via bind-mount** rather than a separate
  managed data disk. Chosen because scope defers video sizing and a single boot disk with declared
  size satisfies FR-1.3/FR-6.2. A dedicated `google_compute_disk` remains a clean future extension
  when recording scales.
- **D-E: Dedicated `shinobi` network tag and `shinobi-ip`/`shinobi-vm-sa` naming.** Chosen to keep
  Shinobi's firewall/identity blast radius separate from reference (FR-5.2), never reusing reference's tag.
- **D-F: `e2-medium` default.** Chosen to give the dedicated video workload headroom (O2);
  adjustable via variable.
- **D-G: No default Tailscale sidecar; contingent fallback only.** By default the stack ships
  **no** Tailscale/VPN service — the VPC's IT-managed gateway is the primary path to the camera,
  replacing reference's tunnel approach, so the standalone `ts` container is intentionally omitted from
  the default compose stack (FR-7.3, O4). **Trigger for the fallback:** if the C7 / Task-9
  camera-reachability probe fails — i.e. the FR-7.1 route-existence check for the lab range
  `10.0.0.0/24` via the IT-managed gateway does not pass, **OR** the FR-7.2 RTSP TCP probe to
  `10.0.0.10:554` does not pass — then, and only then, a Tailscale sidecar **MAY** be added to
  the `shinobi-vm` compose stack as a contingent fallback path to the camera. That fallback mirrors
  the reference Tailscale pattern (an added `tailscale` compose service with `shinobi` joined to the
  tailnet) and sources its auth key from Secret Manager via the same least-privilege path as the
  other secrets (a `shinobi-ts-authkey` secret added to `var.secret_ids` — consistent with NFR-2 /
  NFR-6; see C3). The sidecar is **never a default component** and is absent whenever the probe
  passes. Alternative (making Tailscale a default sidecar, as reference does) rejected: it is unnecessary
  when the VPC route works and adds an avoidable dependency and attack surface.
