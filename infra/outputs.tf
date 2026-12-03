output "vip" {
  description = "Cluster VIP (internal only; GCE alias IP on the first node)."
  value       = local.vip
}

output "ui_url" {
  description = "UI through the first node's public IP (the VIP isn't reachable from outside the VPC)."
  value       = "https://${google_compute_instance.node[local.init.name].network_interface[0].access_config[0].nat_ip}"
}

output "nodes" {
  description = "Per node: zone, internal IP, public IP, MAC pinned in its config."
  value = { for k, n in local.nodes : k => {
    instance   = google_compute_instance.node[k].name
    zone       = n.zone
    role       = n.role
    ip         = n.ip
    public_ip  = google_compute_instance.node[k].network_interface[0].access_config[0].nat_ip
    mac        = n.mac
    data_disks = [for d in local.data_disks : "${google_compute_disk.data[d.key].name} (${d.size_gb} GB ${d.type})" if d.node == k]
  } }
}

output "boot_server" {
  value = {
    instance  = google_compute_instance.boot.name
    zone      = local.boot_zone
    ip        = local.boot_ip
    public_ip = google_compute_instance.boot.network_interface[0].access_config[0].nat_ip
    base_url  = local.base_url
  }
}

output "overlay_mtu" {
  description = "MTU to use for Kube-OVN overlay subnets (Geneve overhead = 100)."
  value       = var.mtu - 100
}

output "ssh_user" {
  value = var.ssh_user
}

output "ui_password" {
  description = "Admin password that scripts/post-install.sh sets."
  value       = random_password.ui_password.result
  sensitive   = true
}

output "os_password" {
  description = "Password of the rancher OS user on the nodes."
  value       = random_password.os_password.result
  sensitive   = true
}

output "watch" {
  description = "Follow a node's install on its serial console."
  value = { for k, n in local.nodes : k =>
    "gcloud compute instances get-serial-port-output ${google_compute_instance.node[k].name} --zone ${n.zone} --project ${var.project} | grep -aE 'HV-KEXEC|Harvester|login:' | tail"
  }
}

output "ssh_public_key" {
  description = "Read by stage 2 (../harvester) for the VMs."
  value       = trimspace(var.ssh_public_key)
}

output "data_disk_wwns" {
  description = <<-EOT
    NVMe EUI of every data disk ("eui." + GCE disk id in hex + 16 zeros). Stage 2 provisions exactly these
    block devices into Longhorn. On GCE metal all Hyperdisks share serial "nvme_card-pd" and the nvme0nX
    numbering changes with attach order, so the WWN is the only reliable identity.
  EOT
  value       = { for k, d in google_compute_disk.data : k => format("eui.%016x0000000000000000", tonumber(d.disk_id)) }
}
