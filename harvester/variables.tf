variable "kubeconfig" {
  description = "Kubeconfig written by ../infra/scripts/post-install.sh."
  type        = string
  default     = "../infra/kubeconfig.yaml"
}

variable "infra_state" {
  description = "Stage 1 state file (local backend). Change if you moved stage 1 to a GCS backend."
  type        = string
  default     = "../infra/terraform.tfstate"
}

variable "namespace" {
  description = "Namespace for images, the overlay network and VMs."
  type        = string
  default     = "default"
}

# ------------------------------------------------------------------ storage

variable "auto_disk_provision_paths" {
  description = <<-EOT
    Harvester setting auto-disk-provision-paths. Keep it EMPTY on GCE: every Hyperdisk (data disks AND volumes a
    CSI driver attaches later) appears as /dev/nvme0nX on the same controller, so any glob also grabs and formats
    CSI-attached volumes. Data disks are provisioned explicitly by WWN instead (see storage.tf).
  EOT
  type        = string
  default     = ""
}

# ------------------------------------------------------------------ network

variable "overlay" {
  description = "Kube-OVN overlay subnet for VMs. MTU comes from stage 1 (VPC MTU - 100)."
  type = object({
    name = optional(string, "vm-overlay")
    cidr = optional(string, "172.20.20.0/24")
    dns  = optional(string, "8.8.8.8") # ONE server: Kube-OVN splits dhcpV4Options on commas
  })
  default = {}
}

variable "overlay_egress_fix" {
  description = <<-EOT
    Kube-OVN v1.17 in non-primary CNI mode (Harvester v1.10) skips natOutgoing: VM packets leave the node with
    their overlay source IP and GCE drops them. This deploys a tiny DaemonSet that keeps a MASQUERADE rule
    for the overlay CIDR on every node. Turn off once Harvester ships a fixed Kube-OVN.
  EOT
  type        = bool
  default     = true
}

# ------------------------------------------------------------------- images

variable "images" {
  description = "Cloud images to import. display_name must be a valid Kubernetes label value (provider v1.9 stores it as a label): no spaces."
  type        = map(object({ display_name = string, url = string }))
  default = {
    "ubuntu-2404" = {
      display_name = "ubuntu-24.04-lts"
      url          = "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
    }
    "opensuse-leap-156" = {
      display_name = "opensuse-leap-15.6"
      url          = "https://download.opensuse.org/repositories/Cloud:/Images:/Leap_15.6/images/openSUSE-Leap-15.6.x86_64-NoCloud.qcow2"
    }
    "debian-13" = {
      display_name = "debian-13"
      url          = "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2"
    }
  }
}

# ---------------------------------------------------------------------- VMs

variable "vm_count" {
  description = "Number of VMs. Images are assigned round-robin; the scheduler spreads them over the nodes."
  type        = number
  default     = 24
}

variable "vm" {
  description = "Size of every VM."
  type = object({
    cpu    = optional(number, 4)
    memory = optional(string, "8Gi")
    disk   = optional(string, "40Gi")
    prefix = optional(string, "tf-vm")
    stress = optional(bool, false) # run stress-ng at ~25% CPU in every VM to make the cluster look busy
  })
  default = {}
}

variable "longhorn_overprovisioning_percent" {
  description = "Longhorn storage-over-provisioning-percentage (default Longhorn value is 100)."
  type        = number
  default     = 200
}
