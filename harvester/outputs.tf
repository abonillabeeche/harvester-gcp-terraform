output "vms" {
  description = "VM name => image."
  value       = { for i, v in kubectl_manifest.vm : v.name => local.image_keys[i % length(local.image_keys)] }
}

output "images" {
  value = { for k, i in harvester_image.img : k => { state = i.state, size_bytes = i.size } }
}

output "storage" {
  value = {
    storage_class             = harvester_storageclass.replicated.name
    replicas                  = local.replicas
    auto_disk_provision_paths = harvester_setting.auto_disk.value
    data_disks                = { for k, o in local.data_blockdevices : o.spec.nodeName => o.spec.devPath... }
  }
}

output "overlay" {
  value = { name = var.overlay.name, cidr = var.overlay.cidr, mtu = local.overlay_mtu }
}
