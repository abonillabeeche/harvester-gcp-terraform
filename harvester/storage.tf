# Add stage 1's data disks to Longhorn, matched by NVMe WWN (stable), never by device name or glob.

locals {
  data_disk_wwns = toset(values(try(local.infra.data_disk_wwns, {})))
}

data "kubernetes_resources" "blockdevices" {
  api_version = "harvesterhci.io/v1beta1"
  kind        = "BlockDevice"
  namespace   = "longhorn-system"
}

locals {
  data_blockdevices = {
    for o in data.kubernetes_resources.blockdevices.objects : o.metadata.name => o
    if contains(local.data_disk_wwns, try(o.status.deviceStatus.details.wwn, "")) && try(o.status.state, "") == "Active"
  }
}

resource "kubectl_manifest" "data_disk" {
  for_each          = local.data_blockdevices
  server_side_apply = true
  force_conflicts   = true
  yaml_body = yamlencode({
    apiVersion = "harvesterhci.io/v1beta1"
    kind       = "BlockDevice"
    metadata   = { name = each.key, namespace = "longhorn-system" }
    spec = {
      devPath     = each.value.spec.devPath
      nodeName    = each.value.spec.nodeName
      provision   = true
      fileSystem  = { forceFormatted = true, mountPoint = "", provisioned = true }
      provisioner = { longhorn = { engineVersion = "LonghornV1" } }
    }
  })
  # NDM keeps devPath current; don't fight it when the nvme number changes after a reboot.
  ignore_fields = ["spec.devPath"]
}
