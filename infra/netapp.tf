# Optional: Google Cloud NetApp Volumes storage pool for VM disks over NFS (RWX => live migration).
# Stage 2 (../harvester) installs NetApp Trident and a StorageClass on top of it.
# Google Cloud NetApp Volumes is a Google service; Trident is NetApp's supported CSI driver for it.

variable "netapp" {
  description = "Google Cloud NetApp Volumes pool. Flex pools start at 1 TiB (1024 GiB)."
  type = object({
    enabled       = optional(bool, false)
    service_level = optional(string, "FLEX") # FLEX | STANDARD | PREMIUM | EXTREME
    capacity_gib  = optional(number, 1024)
    region        = optional(string)                 # default: first node's region
    zone          = optional(string)                 # Flex pools are zonal here; default: first node's zone
    psa_range     = optional(string, "10.62.0.0/20") # Private Service Access range for the NetApp peering
  })
  default = {}
}

locals {
  netapp_region = coalesce(var.netapp.region, local.init.region)
  netapp_zone   = coalesce(var.netapp.zone, local.init.zone)
}

resource "google_compute_global_address" "netapp_psa" {
  count         = var.netapp.enabled ? 1 : 0
  name          = "${var.name}-netapp-psa"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  address       = split("/", var.netapp.psa_range)[0]
  prefix_length = tonumber(split("/", var.netapp.psa_range)[1])
  network       = google_compute_network.net.id
}

resource "google_service_networking_connection" "netapp" {
  count                   = var.netapp.enabled ? 1 : 0
  network                 = google_compute_network.net.id
  service                 = "netapp.servicenetworking.goog"
  reserved_peering_ranges = [google_compute_global_address.netapp_psa[0].name]
  deletion_policy         = "ABANDON" # the peering is removed with the network; avoids a delete-order deadlock
}

resource "google_netapp_storage_pool" "pool" {
  count = var.netapp.enabled ? 1 : 0
  name  = "${var.name}-pool"
  # Zonal Flex pool: location is the ZONE. (Setting `zone` instead asks for a zone-redundant pool, which also
  # needs replica_zone.) Other service levels are regional.
  location      = var.netapp.service_level == "FLEX" ? local.netapp_zone : local.netapp_region
  service_level = var.netapp.service_level
  # New Flex pools must be Flex Unified (file + block) since 2026-09-15; Flex File creation is retired.
  type         = var.netapp.service_level == "FLEX" ? "UNIFIED" : "FILE"
  capacity_gib = var.netapp.capacity_gib
  network      = google_compute_network.net.id
  labels       = var.labels
  depends_on   = [google_service_networking_connection.netapp]
}

data "google_project" "this" {}

resource "google_service_account" "trident" {
  count        = var.netapp.enabled ? 1 : 0
  account_id   = substr("${var.name}-trident", 0, 30)
  display_name = "Harvester Trident for NetApp Volumes (${var.name})"
}

resource "google_project_iam_member" "trident" {
  count   = var.netapp.enabled ? 1 : 0
  project = data.google_project.this.project_id
  role    = "roles/netapp.admin"
  member  = "serviceAccount:${google_service_account.trident[0].email}"
}

resource "google_service_account_key" "trident" {
  count              = var.netapp.enabled ? 1 : 0
  service_account_id = google_service_account.trident[0].name
}

output "netapp" {
  description = "Read by stage 2 (key_json is sensitive)."
  sensitive   = true
  value = var.netapp.enabled ? {
    enabled        = true
    project_number = data.google_project.this.number
    location       = var.netapp.service_level == "FLEX" ? local.netapp_zone : local.netapp_region
    service_level  = lower(var.netapp.service_level)
    pool           = google_netapp_storage_pool.pool[0].name
    network        = google_compute_network.net.name
    export_cidrs   = join(",", flatten([for r in local.regions : [var.subnets[r].cidr]]))
    key_json       = base64decode(google_service_account_key.trident[0].private_key)
  } : { enabled = false, project_number = "", location = "", service_level = "", pool = "", network = "", export_cidrs = "", key_json = "" }
}
