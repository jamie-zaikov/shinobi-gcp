output "external_ip" {
  description = "External IP for the DNS A-record (FR-5.1). Static when enable_static_ip is true."
  value = var.enable_static_ip ? (
    google_compute_address.shinobi_ip[0].address
  ) : google_compute_instance.shinobi_vm.network_interface[0].access_config[0].nat_ip
}

output "app_url" {
  description = "HTTPS URL Caddy serves Shinobi on once DNS resolves (FR-3.2)."
  value       = "https://${var.shinobi_hostname}"
}

output "ssh_command" {
  description = "IAP-tunneled SSH into shinobi-vm."
  value       = "gcloud compute ssh shinobi-vm --zone ${var.zone} --project ${var.project_id} --tunnel-through-iap"
}

output "startup_script_log_command" {
  description = "Tail the boot startup-script log (secret fetch, stack launch, camera probe)."
  value       = "gcloud compute ssh shinobi-vm --zone ${var.zone} --project ${var.project_id} --tunnel-through-iap --command='sudo journalctl -u google-startup-scripts.service --no-pager'"
}

output "camera_check_command" {
  description = "RTSP TCP reachability probe to the lab camera from shinobi-vm (FR-7.2)."
  value       = "gcloud compute ssh shinobi-vm --zone ${var.zone} --project ${var.project_id} --tunnel-through-iap --command=\"timeout 5 bash -c '</dev/tcp/${var.camera_rtsp_host}/${var.camera_rtsp_port}' && echo REACHABLE || echo UNREACHABLE\""
}
