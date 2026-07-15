# Scope: gcp-deploy

<!-- Owned by main session during pre-orchestrator scoping. Read by orchestrator and passed to all specialists. Fill in during scoping; lock before invoking the orchestrator. -->

## One-line description
Deploy Shinobi NVR to GCP by mirroring the existing reference Terraform route (single Compute Engine VM running a docker-compose stack), reusing the IT-managed `your-vpc`, and migrating the current local Shinobi configuration.

## Open questions resolved
<!-- Decisions made during scoping that aren't requirements but constrain them -->
- O1: Deployment target platform → **Single Compute Engine VM running docker-compose**, mirroring `<workspace>/reference/terraform/infra/`. Not Cloud Run / GKE. (source: user, reference terraform recon)
- O2: Where Shinobi runs → **Its own dedicated VM (`shinobi-vm`)** inside the existing `your-vpc` / `your-subnet`, NOT co-located on `reference-vm`. Video I/O should not compete with reference. (source: user)
- O3: Reuse vs create VPC → **Reuse the existing IT-managed `your-vpc` (subnet `your-subnet`, `10.1.0.0/24`, region `us-central1`, project `your-project`)**. Terraform must *reference* these (data sources), NOT create them. (source: user)
- O4: Camera reachability from GCP → **Rely on the VPC's existing IT-managed gateway/route to the lab network**. The your-vpc already has a gateway to the lab network, so `shinobi-vm` can reach the RTSP camera at `10.0.0.10` directly over the VPC. No Tailscale container needed (unlike reference's approach). (source: user)
- O5: Config migration → **Export the existing local Shinobi config (`super.json` / `conf.json` + SQLite DB) and import it into the GCP instance**, preserving the existing monitor/group IDs (group `<group-id>`, monitors `<monitor-id-1>`, `<monitor-id-2>`, `<monitor-id-3>`, `<monitor-id-4>`). Start fresh is rejected because the downstream consumer may reference these IDs. (source: user)
- O6: Database backend → **Keep SQLite** (`DB_TYPE=sqlite3`), matching the local setup and reference's single-VM ethos. No MariaDB. DB persisted on a VM volume. (source: user)

## Discrepancies reconciled
<!-- Conflicts between source documents or stakeholders, and the chosen direction -->
- D1: Local Shinobi config location → Host `./config` bind-mount is EMPTY; the live `super.json`/`conf.json` and SQLite DB live inside the (currently stopped) container's writable layer. Reconciliation: migration procedure must **start the local container and export from inside it**, not copy host files.
- D2: reference terraform state drift → The committed reference HCL is behind its tfvars/state (undeclared `boot_disk_size_gb`/`runner_image` vars; an artifact-registry + task-runner resource present in state but absent from `main.tf`). Reconciliation: treat the reference module as a *pattern reference only*; author a clean, self-consistent Shinobi module rather than copying its drift.
- D3: Camera address vs subnet → Camera `10.0.0.10` is OUTSIDE `your-subnet` `10.1.0.0/24`. Reconciliation: design must verify a VPC route to `10.0.0.0/24` (or the lab range) exists via the IT-managed gateway before assuming reachability; this is a design-phase verification task, not an assumption.

## Scope boundaries
- In v1:
  - Terraform module for a dedicated `shinobi-vm` (COS) in the existing `your-vpc`/`your-subnet`.
  - docker-compose stack: Shinobi container (SQLite), reverse proxy for HTTPS (Caddy, mirroring reference), delivered via VM startup-script.
  - Static external IP + firewall rules (own network tag) + manual DNS A-record procedure.
  - Secrets (admin password, CRON_KEY, PLUGINS_KEY) via GCP Secret Manager, not hardcoded.
  - Migration runbook: export local config/SQLite → import to GCP instance, preserving monitor IDs.
  - Verification that the camera at `10.0.0.10` is reachable from the VM over the VPC.
- Deferred:
  - MariaDB backend (revisit if multi-camera scaling is needed).
  - Recorded-video migration (no recordings currently exist on disk).
  - Persistent video storage sizing/lifecycle beyond a basic boot/data disk (revisit when recording is enabled at scale).
  - Remote GCS Terraform backend (reference also uses local state today).

## Cross-cutting rules
<!-- Constraints that apply across all requirements — e.g., variables-only, no-mocks, single-machine -->
- Reuse existing VPC infrastructure — never create/modify `your-vpc` or `your-subnet`; reference via Terraform data sources.
- No secrets in Terraform, compose files, or committed config — use GCP Secret Manager (the local deploy's hardcoded admin password must NOT be carried into committed files).
- Mirror the reference Terraform conventions (COS VM + startup-script + docker-compose + Caddy + Secret Manager) for operational consistency, but author clean HCL free of the reference module's known drift.
- Target project `your-project`, region `us-central1`, zone `us-central1-a`.

## Sources consulted
- `<workspace>/reference/terraform/infra/` (main.tf, variables.tf, terraform.tfvars, versions.tf) — the reference Terraform route and VPC/subnet/IP/firewall names, Secret Manager pattern, Caddy TLS, COS + startup-script + docker-compose stack.
- `<workspace>/reference/terraform/README.md` — deploy runbook (ADC, secret creation, DNS, IAP SSH, teardown).
- `<workspace>/shinobi/docker-compose.yaml` — the local Shinobi deployment (image `shinobisystems/shinobi:dev`, SQLite, port 8080, hardcoded creds, empty host config/ and videos/).
- `<workspace>/the downstream consumer/.specs/features/sidebar-camera-stream/` (design.md, tasks.md) — RTSP camera `10.0.0.10:554/stream1` and how the downstream consumer consumes Shinobi (MJPEG/HLS).
