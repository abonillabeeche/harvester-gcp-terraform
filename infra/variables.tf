variable "project" {
  description = "GCP project ID."
  type        = string
}

variable "name" {
  description = "Prefix for every resource name (network, instances, firewall rules)."
  type        = string
  default     = "hv"
}

variable "labels" {
  description = "Labels applied to every instance."
  type        = map(string)
  default     = {}
}

variable "admin_cidrs" {
  description = "CIDRs allowed to reach SSH (22), the UI (443) and the Kubernetes API (6443) on the public IPs."
  type        = list(string)
}

variable "ssh_public_key" {
  description = "SSH public key. Used for the Ubuntu phase (user var.ssh_user) and for Harvester's rancher user."
  type        = string
}

variable "ssh_user" {
  description = "Login created in the Ubuntu phase and on the boot server."
  type        = string
  default     = "hvadmin"
}

# ---------------------------------------------------------------- Harvester

variable "harvester_version" {
  description = "Release tag on releases.rancher.com (artifacts are sha512-verified by the boot server)."
  type        = string
  default     = "v1.10.0-rc4"
}

variable "persistent_partition_size" {
  description = "COS_PERSISTENT size; Longhorn v1 gets the rest of the boot disk."
  type        = string
  default     = "150Gi"
}

# --------------------------------------------------------------- Network

variable "mtu" {
  description = <<-EOT
    VPC MTU (1300-8896). Also written to the Harvester management interface.
    Learned the hard way: GCE only applies a VPC MTU change after a full stop/start of every
    instance (reboot/reset don't), and stopping metal releases the host. Set it here, at creation.
  EOT
  type        = number
  default     = 8896

  validation {
    condition     = var.mtu >= 1300 && var.mtu <= 8896
    error_message = "GCE VPC MTU must be between 1300 and 8896."
  }
}

variable "subnets" {
  description = <<-EOT
    One subnet per region used by the nodes or the boot server (the VPC is global, so nodes in
    different regions join each other). vip_cidr is a secondary range; the cluster VIP is an alias IP
    from the first node's region.
  EOT
  type = map(object({
    cidr     = string
    vip_cidr = string
  }))
  default = {
    "europe-west1" = { cidr = "10.60.5.0/24", vip_cidr = "10.61.5.0/24" }
  }
}

variable "vip_host" {
  description = "Host number of the cluster VIP inside the first node's vip_cidr."
  type        = number
  default     = 10
}

# ------------------------------------------------------------------ Nodes

variable "zone" {
  description = "Default zone for nodes and the boot server. Metal capacity is scarce: see scripts/find-capacity.sh."
  type        = string
  default     = "europe-west1-b"
}

variable "machine_type" {
  description = "Default node shape. *-metal = bare metal; anything else gets nested virtualization (cheap test mode)."
  type        = string
  default     = "c3-highcpu-192-metal"
}

variable "nodes" {
  description = <<-EOT
    Ordered list of nodes. The FIRST node creates the cluster and holds the VIP; the rest join.
    host = host number in the region's subnet (pinned IP => known MAC => config rendered up front).
    nic_name / install_device are what the Harvester kernel will call the NIC and boot disk. The node
    checks both in the Ubuntu phase and refuses to kexec if they are wrong (see serial console).
      c3/c4 metal:            enp5s0f0 + /dev/nvme0n1   (verified on c3-highcpu-192-metal)
      nested n2/c3 + gVNIC:   ens4     + /dev/nvme0n1   (nic_type GVNIC, NVMe disk interface)
  EOT
  type = list(object({
    name           = string
    host           = number
    zone           = optional(string)
    machine_type   = optional(string)
    nic_name       = optional(string, "enp5s0f0")
    install_device = optional(string, "/dev/nvme0n1")
    disk_size_gb   = optional(number, 1000)
  }))
  default = [
    { name = "hv-1", host = 2 },
    { name = "hv-2", host = 3 },
  ]

  validation {
    condition     = length(var.nodes) >= 1 && length(distinct([for n in var.nodes : n.name])) == length(var.nodes)
    error_message = "Need at least one node and unique node names."
  }
}

variable "nic_type" {
  description = "vNIC type for non-metal (nested) nodes. Metal uses its fixed IDPF NIC and ignores this."
  type        = string
  default     = "GVNIC"
}

# ------------------------------------------------------------ Boot server

variable "boot_server" {
  description = "Small VM on the VPC that downloads, verifies and serves the installer artifacts + configs over HTTP."
  type = object({
    zone         = optional(string)
    host         = optional(number, 5)
    machine_type = optional(string, "e2-medium")
    disk_size_gb = optional(number, 50)
  })
  default = {}
}

# ----------------------------------------------------------------- Storage

variable "data_disks" {
  description = <<-EOF2
    Extra Hyperdisks attached to EVERY node (hot-attached; adding them never recreates a node).
    Harvester adds them to Longhorn automatically when the Harvester setting auto-disk-provision-paths
    matches (stage 2 in ../harvester sets it to /dev/nvme*). On GCE metal they appear as extra namespaces
    of the boot disk's controller (nvme0n2, ...), and attach order can make the boot disk nvme0n2.
    Hyperdisk Balanced baseline: 3000 IOPS / 140 MiB/s, more with provisioned_iops / provisioned_throughput.
  EOF2
  type = list(object({
    size_gb    = number
    type       = optional(string, "hyperdisk-balanced")
    iops       = optional(number)
    throughput = optional(number) # MiB/s
  }))
  default = []
}

variable "bootstrap_image" {
  description = <<-EOT
    Image the metal nodes and the boot server start from before Harvester replaces it. Needs UEFI_COMPATIBLE and
    IDPF (C3 metal's NIC). openSUSE Leap carries no premium license. Avoid premium images such as on-demand SLES:
    GCE keeps the image license on the boot disk, so it would keep billing after Harvester is installed.
    Changing it never recreates existing nodes (ignore_changes).
  EOT
  type        = string
  default     = "opensuse-cloud/opensuse-leap"
}
