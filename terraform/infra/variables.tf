variable "project_id" {
  description = "GCP project ID for the Shinobi deployment. No default so plan fails fast if unset (NFR-4)."
  type        = string
}

variable "region" {
  description = "GCP region for regional resources (NFR-4)."
  type        = string
  default     = "us-central1"
}

variable "zone" {
  description = "GCP zone for the Shinobi Compute Engine instance (NFR-4)."
  type        = string
  default     = "us-central1-a"
}

variable "machine_type" {
  description = "Machine type for shinobi-vm; sized for dedicated video I/O headroom."
  type        = string
  default     = "e2-medium"
}

variable "boot_image" {
  description = "Boot image family for the Container-Optimized OS instance (FR-1.2)."
  type        = string
  default     = "cos-cloud/cos-stable"
}

variable "boot_disk_size_gb" {
  description = "Boot disk size in GB for OS, container stack, and SQLite data (FR-1.3)."
  type        = number
  default     = 30
}

variable "network_name" {
  description = "Name of the existing VPC network, resolved by data source (FR-2). Used only in local mode (subnetwork_self_link empty). Set the real value in terraform.tfvars."
  type        = string
  default     = "default"
}

variable "subnet_name" {
  description = "Name of the existing subnetwork, resolved by data source (FR-2). Used only in local mode (subnetwork_self_link empty). Set the real value in terraform.tfvars."
  type        = string
  default     = "default"
}

variable "subnetwork_self_link" {
  description = <<-EOT
    Full self-link of the subnetwork to attach the VM to.
    LOCAL mode (default, ""): attach to network_name/subnet_name via data sources and create the
    local firewall rules (public 80/443 + IAP-SSH 22).
    SHARED-VPC mode (non-empty self-link): attach directly to the given Shared VPC subnet and
    create NO local firewall rules (firewall is managed in the host project). Requires
    compute.networkUser on the subnet for the VM service account AND the deployer.
    NOTE: attaching to a Shared VPC does not by itself guarantee a route to an on-prem/lab
    network; verify reachability (see the camera RTSP probe) before relying on it.
  EOT
  type        = string
  default     = ""
}

variable "shinobi_hostname" {
  description = "Public hostname for Caddy TLS termination and the DNS A-record target (FR-3.2, FR-5.3). Deployment-specific; set in terraform.tfvars (no default so plan fails fast if unset)."
  type        = string
}

variable "shinobi_image_tag" {
  description = "Container image tag for shinobisystems/shinobi (FR-3.1); used only when shinobi_image_digest is empty."
  type        = string
  default     = "dev"
}

variable "shinobi_image_digest" {
  description = <<-EOT
    Pinned image digest for shinobisystems/shinobi in the form 'sha256:<hex>' (Risk R4, NFR-5).
    When set, the compose stack references shinobisystems/shinobi@<digest> for reproducible
    deploys and shinobi_image_tag is ignored. Resolve the digest before deploying with:
      docker buildx imagetools inspect shinobisystems/shinobi:dev
    (see README "Pin the Shinobi image"). Left empty here because the digest cannot be resolved
    in an offline build; the operator must set it prior to apply.
  EOT
  type        = string
  default     = ""
}

variable "admin_user" {
  description = "Shinobi admin account login (non-secret; the password comes from Secret Manager). Deployment-specific; set in terraform.tfvars (no default so plan fails fast if unset)."
  type        = string
}

variable "network_tag" {
  description = "Dedicated firewall network tag for Shinobi; not shared with any other deployment (FR-5.2)."
  type        = string
  default     = "shinobi"
}

variable "app_source_cidrs" {
  description = "Source CIDR ranges allowed to reach Caddy on ports 80/443 (FR-5.2)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "ssh_source_cidrs" {
  description = "Optional source CIDR ranges allowed direct SSH; prefer IAP."
  type        = list(string)
  default     = []
}

variable "enable_iap_ssh" {
  description = "Whether to enable the IAP SSH firewall rule and IAP API."
  type        = bool
  default     = true
}

variable "enable_static_ip" {
  description = "Whether to reserve a static external IP for the instance (FR-5.1)."
  type        = bool
  default     = true
}

variable "secret_ids" {
  description = "Secret Manager secret IDs the VM service account may access, one IAM binding each (FR-4.3, NFR-6)."
  type        = list(string)
  default     = ["shinobi-admin-password", "shinobi-cron-key", "shinobi-plugins-key"]
}

variable "camera_rtsp_host" {
  description = "Camera host targeted by the RTSP reachability check (FR-7.2). Deployment-specific internal address; set in terraform.tfvars (no default so it never ships a real address)."
  type        = string
}

variable "camera_rtsp_port" {
  description = "Camera RTSP TCP port targeted by the reachability check (FR-7.2)."
  type        = number
  default     = 554
}

variable "lab_camera_cidr" {
  description = "Lab camera CIDR range verified for VPC route existence (FR-7.1). Deployment-specific internal range; set in terraform.tfvars (no default so it never ships a real range)."
  type        = string
}

variable "vm_desired_status" {
  description = "Desired instance status; must be RUNNING or TERMINATED."
  type        = string
  default     = "RUNNING"
}

variable "labels" {
  description = "Labels applied to resources for cost and monitoring attribution."
  type        = map(string)
  default     = {}
}
