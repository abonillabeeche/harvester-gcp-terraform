# Optional: GCP identity for the Compute Engine PD CSI driver that stage 2 (../harvester) can install so VMs use
# Hyperdisk volumes directly (multi-writer Hyperdisk Balanced => RWX block => live migration within one zone).
#
# NOT SUPPORTED BY GOOGLE outside GKE. Tested 2026-12-03 on c3-highcpu-192-metal + Harvester v1.10.0-rc4.
# Permissions follow the driver's deploy/setup-project.sh minus its roles/editor grant.

variable "pd_csi" {
  description = "Create the service account + key for the PD CSI driver (stage 2 installs the driver when this is on)."
  type        = bool
  default     = false
}

resource "google_project_iam_custom_role" "pd_csi" {
  count       = var.pd_csi ? 1 : 0
  role_id     = replace("${var.name}_pd_csi_driver", "-", "_")
  title       = "${var.name} PD CSI driver (attach/detach)"
  description = "Instance and disk permissions the GCE PD CSI driver needs (from the driver's custom role)."
  permissions = [
    "compute.instances.get",
    "compute.instances.attachDisk",
    "compute.instances.detachDisk",
    "compute.disks.get",
  ]
}

resource "google_service_account" "pd_csi" {
  count        = var.pd_csi ? 1 : 0
  account_id   = substr("${var.name}-pdcsi", 0, 30)
  display_name = "Harvester PD CSI driver (${var.name})"
}

resource "google_project_iam_member" "pd_csi" {
  for_each = var.pd_csi ? toset([
    "roles/compute.storageAdmin",
    "roles/iam.serviceAccountUser",
    "projects/${data.google_project.this.project_id}/roles/${replace("${var.name}_pd_csi_driver", "-", "_")}",
  ]) : toset([])
  project    = data.google_project.this.project_id
  role       = each.value
  member     = "serviceAccount:${google_service_account.pd_csi[0].email}"
  depends_on = [google_project_iam_custom_role.pd_csi]
}

resource "google_service_account_key" "pd_csi" {
  count              = var.pd_csi ? 1 : 0
  service_account_id = google_service_account.pd_csi[0].name
}

output "pd_csi" {
  description = "Read by stage 2. key_json is the service account key (sensitive)."
  sensitive   = true
  value = var.pd_csi ? {
    enabled  = true
    key_json = base64decode(google_service_account_key.pd_csi[0].private_key)
    zones    = distinct([for n in local.nodes : n.zone])
  } : { enabled = false, key_json = "", zones = [] }
}
