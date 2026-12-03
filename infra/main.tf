locals {
  # ---- nodes, in order; first one creates the cluster
  node_list = [for i, n in var.nodes : merge(n, {
    index        = i
    zone         = coalesce(n.zone, var.zone)
    machine_type = coalesce(n.machine_type, var.machine_type)
    region       = join("-", slice(split("-", coalesce(n.zone, var.zone)), 0, 2))
    role         = i == 0 ? "create" : "join"
  })]

  init        = local.node_list[0]
  boot_zone   = coalesce(var.boot_server.zone, local.init.zone)
  boot_region = join("-", slice(split("-", local.boot_zone), 0, 2))

  regions = toset(concat([for n in local.node_list : n.region], [local.boot_region]))

  vip     = cidrhost(var.subnets[local.init.region].vip_cidr, var.vip_host)
  boot_ip = cidrhost(var.subnets[local.boot_region].cidr, var.boot_server.host)

  nodes = { for n in local.node_list : n.name => merge(n, {
    metal = strcontains(n.machine_type, "-metal")
    ip    = cidrhost(var.subnets[n.region].cidr, n.host)
    # GCE MACs are 42:01 + the IPv4 address in hex, so the config can pin hwAddr before the VM exists.
    mac = format("42:01:%s", join(":", [for o in split(".", cidrhost(var.subnets[n.region].cidr, n.host)) : format("%02x", tonumber(o))]))
  }) }

  boot_path = random_id.boot_path.hex
  base_url  = "http://${local.boot_ip}/${local.boot_path}"

  # ---- rendered Harvester install configs (served by the boot server under a random path)
  configs = { for k, n in local.nodes : k => templatefile("${path.module}/templates/harvester-config.yaml.tftpl", {
    role                      = n.role
    hostname                  = n.name
    token                     = random_password.cluster_token.result
    os_password               = random_password.os_password.result
    ssh_public_key            = trimspace(var.ssh_public_key)
    vip                       = local.vip
    nic_name                  = n.nic_name
    mac                       = n.mac
    mtu                       = var.mtu
    install_device            = n.install_device
    persistent_partition_size = var.persistent_partition_size
    iso_url                   = "${local.base_url}/harvester-${var.harvester_version}-amd64.iso"
  }) }
}

check "subnets_cover_regions" {
  assert {
    condition     = alltrue([for r in local.regions : contains(keys(var.subnets), r)])
    error_message = "var.subnets needs an entry for every region used by nodes or the boot server: ${join(", ", local.regions)}"
  }
}

resource "random_id" "boot_path" {
  byte_length = 8
}

resource "random_password" "cluster_token" {
  length  = 32
  special = false
}

resource "random_password" "os_password" {
  length  = 20
  special = false
}

resource "random_password" "ui_password" {
  length  = 20
  special = false
}

# ------------------------------------------------------------------ network

resource "google_compute_network" "net" {
  name                    = "${var.name}-net"
  auto_create_subnetworks = false
  mtu                     = var.mtu
}

resource "google_compute_subnetwork" "sub" {
  for_each      = local.regions
  name          = "${var.name}-${each.key}"
  network       = google_compute_network.net.id
  region        = each.key
  ip_cidr_range = var.subnets[each.key].cidr

  secondary_ip_range {
    range_name    = "vips"
    ip_cidr_range = var.subnets[each.key].vip_cidr
  }
}

resource "google_compute_firewall" "admin" {
  name          = "${var.name}-admin"
  network       = google_compute_network.net.id
  source_ranges = var.admin_cidrs

  allow {
    protocol = "tcp"
    ports    = ["22", "443", "6443"]
  }
}

resource "google_compute_firewall" "internal" {
  name          = "${var.name}-internal"
  network       = google_compute_network.net.id
  source_ranges = flatten([for r in local.regions : [var.subnets[r].cidr, var.subnets[r].vip_cidr]])

  allow {
    protocol = "all"
  }
}

# ------------------------------------------------------------- boot server

resource "google_compute_instance" "boot" {
  name         = "${var.name}-boot"
  zone         = local.boot_zone
  machine_type = var.boot_server.machine_type
  labels       = merge(var.labels, { purpose = "harvester-boot" })

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = var.boot_server.disk_size_gb
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.sub[local.boot_region].id
    network_ip = local.boot_ip
    access_config {} # egress to releases.rancher.com + admin SSH
  }

  metadata = merge(
    {
      ssh-keys = "${var.ssh_user}:${trimspace(var.ssh_public_key)}"
      startup-script = templatefile("${path.module}/templates/boot-startup.sh.tftpl", {
        version   = var.harvester_version
        boot_path = local.boot_path
      })
    },
    # Install configs (contain the cluster token): readable by anyone with compute.instances.get
    # in the project. scripts/post-install.sh deletes the served copies once the cluster is up.
    { for k, c in local.configs : "hv-config-${k}" => c },
  )

  lifecycle {
    ignore_changes = [boot_disk[0].initialize_params[0].image]
  }
}

# ------------------------------------------------------------------- nodes

resource "google_compute_instance" "node" {
  for_each     = local.nodes
  name         = "${var.name}-${each.key}"
  zone         = each.value.zone
  machine_type = each.value.machine_type
  labels       = merge(var.labels, { purpose = "harvester", role = each.value.role })

  scheduling {
    on_host_maintenance = "TERMINATE" # required on metal
    automatic_restart   = true
  }

  dynamic "advanced_machine_features" {
    for_each = each.value.metal ? [] : [1]
    content {
      enable_nested_virtualization = true
    }
  }

  boot_disk {
    interface = each.value.metal ? null : "NVME"
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      type  = "hyperdisk-balanced" # metal only takes Hyperdisk
      size  = each.value.disk_size_gb
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.sub[each.value.region].id
    network_ip = each.value.ip
    nic_type   = each.value.metal ? null : var.nic_type
    access_config {}

    dynamic "alias_ip_range" {
      for_each = each.value.role == "create" ? [1] : []
      content {
        ip_cidr_range         = "${local.vip}/32"
        subnetwork_range_name = "vips"
      }
    }
  }

  metadata = {
    ssh-keys           = "${var.ssh_user}:${trimspace(var.ssh_public_key)}"
    serial-port-enable = "TRUE"
    startup-script = templatefile("${path.module}/templates/node-startup.sh.tftpl", {
      name           = each.key
      role           = each.value.role
      version        = var.harvester_version
      base_url       = local.base_url
      vip            = local.vip
      nic_name       = each.value.nic_name
      install_device = each.value.install_device
      mtu            = var.mtu
    })
  }

  lifecycle {
    # The image family moves; after install the disk holds Harvester anyway. Never recreate for that.
    # Data disks are managed by google_compute_attached_disk below.
    ignore_changes = [boot_disk[0].initialize_params[0].image, attached_disk]
  }

  depends_on = [google_compute_firewall.internal]
}

# ------------------------------------------------------------- data disks

locals {
  data_disks = { for d in flatten([
    for k, n in local.nodes : [
      for i, spec in var.data_disks : merge(spec, { key = "${k}-data-${i}", node = k, zone = n.zone, index = i })
    ]
  ]) : d.key => d }
}

resource "google_compute_disk" "data" {
  for_each               = local.data_disks
  name                   = "${var.name}-${each.key}"
  zone                   = each.value.zone
  type                   = each.value.type
  size                   = each.value.size_gb
  provisioned_iops       = each.value.iops
  provisioned_throughput = each.value.throughput
  labels                 = merge(var.labels, { purpose = "harvester-data" })
}

resource "google_compute_attached_disk" "data" {
  for_each    = local.data_disks
  disk        = google_compute_disk.data[each.key].id
  instance    = google_compute_instance.node[each.value.node].id
  device_name = "data-${each.value.index}"
}
