# Requirements: gcp-deploy (Shinobi NVR on GCP)

## Overview
Deploy the Shinobi NVR to Google Cloud Platform by mirroring the existing reference Terraform route: a single Compute Engine VM (Container-Optimized OS) running a docker-compose stack (Shinobi + Caddy for TLS), provisioned via a startup-script. The deployment reuses the IT-managed `your-vpc`/`your-subnet` by reference only, sources all secrets from GCP Secret Manager, and migrates the current local Shinobi configuration while preserving existing group/monitor IDs so downstream consumers remain valid.

---

## Functional Requirements

### FR-1: Terraform Provisions a Dedicated Shinobi VM
**When** the Terraform configuration is applied, **the system shall** create a single dedicated Compute Engine VM named `shinobi-vm` running Container-Optimized OS (COS) in project `your-project`, region `us-central1`, zone `us-central1-a`.

#### FR-1.1: Dedicated Host (Not Co-located)
The system shall provision `shinobi-vm` as a separate instance from `reference-vm`; the Shinobi stack shall not be co-located on the reference VM.
- Acceptance: `terraform apply` produces a `google_compute_instance` resource named `shinobi-vm` distinct from any reference instance; no Shinobi container is scheduled onto `reference-vm`.

#### FR-1.2: Container-Optimized OS Boot Image
The system shall provision the VM from a Container-Optimized OS image.
- Acceptance: the instance boot disk uses a `cos-cloud` COS image family.

#### FR-1.3: Boot/Data Disk for Persistence
The system shall attach persistent disk capacity to the VM sufficient to hold the OS, the docker-compose stack, and the SQLite database.
- Acceptance: the instance has at least a boot disk defined in HCL with an explicit size; disk size is set via a declared Terraform variable (no undeclared variables).

#### FR-1.4: Clean, Self-Consistent HCL
The system shall be authored as clean HCL where every referenced variable is declared and every resource in the module is expressed in the configuration.
- Acceptance: `terraform validate` passes; there are no undeclared variables and no state-only resources that are absent from the configuration (i.e., the module does not reproduce the reference module's known drift).

---

### FR-2: Reuse the IT-Managed VPC by Reference
**When** the Terraform configuration is applied, **the system shall** attach `shinobi-vm` to the existing IT-managed `your-vpc` network and `your-subnet` subnetwork (`10.1.0.0/24`, `us-central1`) using Terraform data sources.

#### FR-2.1: Data-Source-Only Network References
The system shall reference `your-vpc` and `your-subnet` via `data` sources and shall not declare `google_compute_network` or `google_compute_subnetwork` managed resources for them.
- Acceptance: HCL contains `data "google_compute_network"` and `data "google_compute_subnetwork"` (or equivalent) for the reference network/subnet; no managed resource creates or modifies them.

#### FR-2.2: No Mutation of Shared Network
**If** the Terraform plan would create, modify, or destroy `your-vpc` or `your-subnet`, **the system shall** be considered non-conforming and the plan must be corrected.
- Acceptance: `terraform plan` shows no create/update/delete actions against the VPC or subnet.

---

### FR-3: Docker-Compose Stack via Startup-Script
**When** `shinobi-vm` boots, **the system shall** run a VM startup-script that launches a docker-compose stack containing the Shinobi container and a Caddy reverse-proxy container.

#### FR-3.1: Shinobi Container
The system shall run the Shinobi container using the same image lineage as the local deployment (`shinobisystems/shinobi`) configured for SQLite.
- Acceptance: the compose service for Shinobi is present with `DB_TYPE=sqlite3` (see FR-6); the service starts and its web UI is reachable internally on its configured port.

#### FR-3.2: Caddy Reverse Proxy for HTTPS
The system shall run a Caddy container that terminates TLS and reverse-proxies HTTPS traffic to the Shinobi container, mirroring the reference TLS pattern.
- Acceptance: after boot and DNS resolution, an HTTPS request to the configured hostname is served with a valid certificate and proxied to Shinobi.

#### FR-3.3: Startup-Script Delivery
The system shall deliver the compose stack and its configuration to the VM via the instance startup-script (metadata), not via manual post-provision steps.
- Acceptance: a fresh `terraform apply` results in a running stack without manual container commands on the VM.

#### FR-3.4: Stack Restart Resilience
**When** the VM reboots, **the system shall** bring the docker-compose stack back up automatically.
- Acceptance: after a VM restart, Shinobi and Caddy containers return to running state without manual intervention.

---

### FR-4: Secrets via GCP Secret Manager
**When** the stack starts, **the system shall** obtain the Shinobi admin password, `CRON_KEY`, and `PLUGINS_KEY` from GCP Secret Manager at runtime.

#### FR-4.1: Secrets Not in Code
The system shall not contain the admin password, `CRON_KEY`, or `PLUGINS_KEY` (nor any other credential) in Terraform files, compose files, or committed configuration.
- Acceptance: a scan of committed files finds no hardcoded secret values; secret values are referenced by Secret Manager name/version.

#### FR-4.2: Hardcoded Local Password Not Carried Over
The system shall not carry the local deployment's hardcoded admin password into any committed file.
- Acceptance: the local hardcoded password string does not appear in the repository; the GCP admin password is a distinct value stored only in Secret Manager.

#### FR-4.3: VM Access to Secrets
The system shall grant `shinobi-vm` (via its service account) least-privilege read access to the required secrets.
- Acceptance: the VM service account has `roles/secretmanager.secretAccessor` (or narrower binding) limited to the Shinobi secrets; the startup-script successfully reads them at boot.

---

### FR-5: Networking — Static IP, Firewall, and DNS
**When** the Terraform configuration is applied, **the system shall** provision a static external IP, firewall rules scoped to Shinobi, and document the DNS A-record procedure.

#### FR-5.1: Static External IP
The system shall reserve a static external IP address and assign it to `shinobi-vm`.
- Acceptance: a `google_compute_address` is created and bound to the instance's external interface; the IP is stable across VM restarts.

#### FR-5.2: Firewall Rules with Dedicated Tag
The system shall create firewall rules that permit inbound HTTPS (and HTTP for ACME/redirect as required by Caddy) to `shinobi-vm`, scoped by a network tag dedicated to Shinobi (not reusing reference's tag).
- Acceptance: firewall rules target the Shinobi-specific network tag; the tag is applied to `shinobi-vm`; ingress is limited to the ports Caddy requires.

#### FR-5.3: Manual DNS A-Record Procedure
The system shall document a manual procedure to create a DNS A-record pointing the chosen hostname to the reserved static IP.
- Acceptance: the runbook contains ordered steps to create the A-record and states which hostname and IP to use; DNS automation is explicitly not required for v1.

---

### FR-6: SQLite Persistence
**When** the Shinobi container runs, **the system shall** use SQLite (`DB_TYPE=sqlite3`) with the database file persisted on a VM-attached volume.

#### FR-6.1: SQLite Backend Only
The system shall configure Shinobi with `DB_TYPE=sqlite3` and shall not provision a MariaDB backend.
- Acceptance: Shinobi environment/config specifies SQLite; no MariaDB service or resource exists in the stack.

#### FR-6.2: Database Persisted Across Container Lifecycle
The system shall store the SQLite database on a persistent VM volume mounted into the Shinobi container.
- Acceptance: the SQLite file resides on a host path (persistent disk) bind-mounted into the container; recreating the container preserves the database contents.

---

### FR-7: Camera Reachability Verification
**When** provisioning is complete, **the system shall** verify that the RTSP camera at `10.0.0.10` is reachable from `shinobi-vm` over the VPC.

#### FR-7.1: Verify VPC Route to Lab Range
The system shall verify that a VPC route exists (via the IT-managed gateway) allowing `shinobi-vm` to reach the lab range containing `10.0.0.10`, which is outside `your-subnet` (`10.1.0.0/24`).
- Acceptance: a verification step confirms a route to the lab range (e.g., `10.0.0.0/24`) exists; reachability is confirmed, not assumed.

#### FR-7.2: Confirm RTSP Connectivity from the VM
The system shall provide a verification step confirming `shinobi-vm` can open a TCP connection to the camera's RTSP endpoint (`10.0.0.10:554`).
- Acceptance: the runbook includes a check (e.g., connection test to `10.0.0.10:554`) that passes from the VM; a failure is surfaced as a blocking issue.

#### FR-7.3: No Tailscale Sidecar by Default (Contingent Fallback Permitted)
The system shall not include a Tailscale container or VPN sidecar for camera reachability **by default**; the VPC's IT-managed gateway is the primary path to the camera. **Where** the Task 9 camera-reachability probe fails — that is, the FR-7.1 VPC route-existence check for the lab range (`10.0.0.0/24`) or the FR-7.2 RTSP TCP probe to `10.0.0.10:554` does not pass — **the system shall** be permitted to add a Tailscale sidecar as a contingent fallback path to the camera.
- Acceptance: by default no Tailscale service appears in the compose stack and camera access relies on the existing VPC route; a Tailscale sidecar may be added only when the camera-reachability probe (FR-7.1 route check plus FR-7.2 RTSP TCP probe) fails.

---

### FR-8: Configuration and Database Migration Preserving IDs
**When** the operator runs the migration runbook, **the system shall** export the existing local Shinobi configuration and SQLite database and import them into the GCP instance while preserving all existing group and monitor IDs.

#### FR-8.1: Export from the Running Local Container
The system shall export the live `super.json`/`conf.json` and SQLite database from inside the local Shinobi container's writable layer (the host `./config` bind-mount is empty), which requires starting the currently-stopped local container to perform the export.
- Acceptance: the runbook instructs starting the local container and exporting config/DB from inside it; it does not rely on copying the empty host `./config` directory.

#### FR-8.2: Preserve Group and Monitor IDs
The system shall import the migrated configuration such that the group ID `<group-id>` and monitor IDs `<monitor-id-1>`, `<monitor-id-2>`, `<monitor-id-3>`, `<monitor-id-4>` are preserved unchanged.
- Acceptance: after import, querying the GCP Shinobi instance shows the same group and monitor IDs; no start-fresh/regenerate-IDs path is used.

#### FR-8.3: Import into GCP Instance
The system shall import the exported configuration and SQLite database into the GCP Shinobi instance so that monitors resolve against the camera and appear operational.
- Acceptance: after import and stack restart, the migrated monitors are present in the GCP instance and reference the camera endpoint.

#### FR-8.4: Sanitize Migrated Credentials
The system shall ensure the migrated configuration does not reintroduce the local hardcoded admin password into committed files; the operational admin credential is sourced from Secret Manager (see FR-4).
- Acceptance: the migrated/committed config contains no plaintext admin password; authentication uses the Secret Manager-sourced value.

---

## Non-Functional Requirements

### NFR-1: Shared Network Immutability
The system shall never create or modify `your-vpc` or `your-subnet`; all references to them are read-only data sources.
- Acceptance: verified by FR-2.1/FR-2.2; enforced across all Terraform operations.

### NFR-2: No Secrets in Version-Controlled Artifacts
The system shall keep all secrets out of Terraform, compose files, and committed configuration, sourcing them exclusively from GCP Secret Manager.
- Acceptance: verified by FR-4.1/FR-4.2/FR-8.4; a repository secret scan finds no credential values.

### NFR-3: Mirror reference Conventions with Clean HCL
The system shall follow the reference Terraform operational conventions (COS VM + startup-script + docker-compose + Caddy + Secret Manager) for consistency, while being authored as clean, self-consistent HCL free of the reference module's known drift.
- Acceptance: structure and workflow mirror the reference route; `terraform validate` passes; no undeclared variables or state-only resources (see FR-1.4).

### NFR-4: Target Environment Fixed
The system shall target project `your-project`, region `us-central1`, and zone `us-central1-a`.
- Acceptance: these values are set in Terraform variables/config and used consistently across all resources.

### NFR-5: Reproducible Provisioning
The system shall provision the full stack from a fresh `terraform apply` plus the documented runbook steps, with no undocumented manual actions on the VM.
- Acceptance: a clean apply followed by the runbook yields a running, TLS-terminated, camera-connected Shinobi instance.

### NFR-6: Least-Privilege VM Identity
The system shall grant `shinobi-vm` only the IAM permissions required to run the stack and read its secrets.
- Acceptance: the VM service account's roles are limited to what boot, logging, and secret access require (see FR-4.3).

---

## Out of Scope (Deferred)
- MariaDB backend (revisit if multi-camera scaling is needed).
- Recorded-video migration (no recordings currently exist on disk).
- Persistent video storage sizing/lifecycle beyond a basic boot/data disk (revisit when recording is enabled at scale).
- Remote GCS Terraform backend (local state is used today, consistent with reference).
- Automated DNS record management (v1 uses a manual A-record procedure — see FR-5.3).

Note: Tailscale/VPN-based camera connectivity is not a default component — the existing VPC route is the primary path — but it is not flatly out of scope: a Tailscale sidecar is permitted as a contingent fallback if the camera-reachability probe fails (see FR-7.3).

## Open Questions
- None. All scoping decisions (O1-O6) and reconciled discrepancies (D1-D3) are resolved in `scope.md` and reflected above.
