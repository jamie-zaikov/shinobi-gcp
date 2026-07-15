provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}

# Enable the GCP APIs the Shinobi deployment depends on.
resource "google_project_service" "compute" {
  service            = "compute.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "iam" {
  service            = "iam.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "secretmanager" {
  service            = "secretmanager.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "logging" {
  service            = "logging.googleapis.com"
  disable_on_destroy = false
}

# IAP API is only required when IAP-based SSH is enabled.
resource "google_project_service" "iap" {
  count              = var.enable_iap_ssh ? 1 : 0
  service            = "iap.googleapis.com"
  disable_on_destroy = false
}

locals {
  # LOCAL mode = attach to this project's VPC via data sources + manage local
  # firewall. SHARED-VPC mode = attach directly to a Shared VPC subnet self-link,
  # where firewall lives in the host project.
  local_mode = var.subnetwork_self_link == ""

  subnetwork = local.local_mode ? data.google_compute_subnetwork.subnet[0].id : var.subnetwork_self_link

  # Prefer a digest-pinned image reference for reproducibility (Risk R4, NFR-5).
  # When shinobi_image_digest is set, it wins; otherwise fall back to the tag.
  shinobi_image = var.shinobi_image_digest != "" ? "shinobisystems/shinobi@${var.shinobi_image_digest}" : "shinobisystems/shinobi:${var.shinobi_image_tag}"
}

# Reference the IT-managed VPC and subnet by data source only (FR-2, NFR-1) in
# LOCAL mode. The shared network is immutable from this module: no
# google_compute_network/subnetwork managed resource exists anywhere here, so a
# plan never creates, modifies, or destroys the referenced network/subnet.
data "google_compute_network" "vpc" {
  count = local.local_mode ? 1 : 0
  name  = var.network_name
}

data "google_compute_subnetwork" "subnet" {
  count  = local.local_mode ? 1 : 0
  name   = var.subnet_name
  region = var.region
}

# --- Service account + least-privilege IAM (C4, FR-4.3, NFR-6) -----------------

resource "google_service_account" "shinobi_vm_sa" {
  account_id   = "shinobi-vm-sa"
  display_name = "Shinobi VM service account"
}

# Per-secret secretAccessor bindings — one per secret, never a project-wide grant.
resource "google_secret_manager_secret_iam_member" "shinobi_secret_access" {
  for_each  = toset(var.secret_ids)
  project   = var.project_id
  secret_id = each.value
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.shinobi_vm_sa.email}"
}

# The SA needs only logWriter beyond the per-secret accessor bindings so that
# google-logging-enabled startup logs reach Cloud Logging (NFR-6).
resource "google_project_iam_member" "shinobi_log_writer" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.shinobi_vm_sa.email}"
}

# --- Networking: static IP + firewall (C5, FR-5.1, FR-5.2) ---------------------

resource "google_compute_address" "shinobi_ip" {
  count  = var.enable_static_ip ? 1 : 0
  name   = "shinobi-ip"
  region = var.region
  labels = var.labels

  lifecycle {
    prevent_destroy = true
  }
}

# Firewall rules are created only in LOCAL mode. In SHARED-VPC mode these rules
# must be created in the Shared VPC host project by the network team, targeting
# the `shinobi` network tag / VM service account.
# Only Caddy's ports are exposed; 8080 (Shinobi) is never opened externally.
resource "google_compute_firewall" "shinobi_allow_http_https" {
  count   = local.local_mode ? 1 : 0
  name    = "shinobi-allow-http-https"
  network = data.google_compute_network.vpc[0].id

  allow {
    protocol = "tcp"
    ports    = ["80", "443"]
  }

  source_ranges = var.app_source_cidrs
  target_tags   = [var.network_tag]
}

# SSH via IAP only (no public 22) when enabled — Google IAP source range.
resource "google_compute_firewall" "shinobi_allow_iap_ssh" {
  count   = local.local_mode && var.enable_iap_ssh ? 1 : 0
  name    = "shinobi-allow-iap-ssh"
  network = data.google_compute_network.vpc[0].id

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  source_ranges = ["35.235.240.0/20"]
  target_tags   = [var.network_tag]
}

# Optional direct SSH from explicit CIDRs; created only when provided.
resource "google_compute_firewall" "shinobi_allow_ssh" {
  count   = local.local_mode && length(var.ssh_source_cidrs) > 0 ? 1 : 0
  name    = "shinobi-allow-ssh"
  network = data.google_compute_network.vpc[0].id

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  source_ranges = var.ssh_source_cidrs
  target_tags   = [var.network_tag]
}

# --- Compute instance (C1, C6, FR-1) ------------------------------------------

resource "google_compute_instance" "shinobi_vm" {
  name         = "shinobi-vm"
  machine_type = var.machine_type
  zone         = var.zone
  tags         = [var.network_tag]
  labels       = var.labels

  # desired_status supports pausing billing by setting it to TERMINATED.
  desired_status            = var.vm_desired_status
  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image = var.boot_image
      size  = var.boot_disk_size_gb
      type  = "pd-standard"
    }
  }

  # Attach to the local subnet (LOCAL mode) or the Shared VPC subnet self-link
  # (SHARED-VPC mode) — see local.subnetwork.
  network_interface {
    subnetwork = local.subnetwork

    access_config {
      # A public IP is required for Caddy's Let's Encrypt ACME challenge.
      nat_ip = var.enable_static_ip ? google_compute_address.shinobi_ip[0].address : null
    }
  }

  service_account {
    email  = google_service_account.shinobi_vm_sa.email
    scopes = ["cloud-platform"]
  }

  metadata = {
    google-logging-enabled = "true"
    startup-script = templatefile("${path.module}/templates/startup-script.sh.tftpl", {
      project_id       = var.project_id
      admin_user       = var.admin_user
      shinobi_hostname = var.shinobi_hostname
      shinobi_image    = local.shinobi_image
      camera_rtsp_host = var.camera_rtsp_host
      camera_rtsp_port = var.camera_rtsp_port
    })
  }

  depends_on = [
    google_project_service.compute,
    google_project_service.secretmanager,
    google_secret_manager_secret_iam_member.shinobi_secret_access,
  ]
}
