# Optional: GCE PD CSI driver + a Hyperdisk Balanced RWX (multi-writer, Block) StorageClass per zone.
# Turned on by stage 1's `pd_csi = true`. NOT SUPPORTED BY GOOGLE outside GKE.
#
# What works (tested 2026-12-03, c3-highcpu-192-metal, Harvester v1.10.0-rc4):
#   - image import straight onto Hyperdisk (VirtualMachineImage backend "cdi")
#   - VM root disk on Hyperdisk RWX, live migration between nodes of the SAME zone (~1 s, disk briefly attached
#     to both instances, then only to the target)
# Limits: zonal disks => VMs must stay in their zone (StorageClass allowedTopologies + VM zone affinity);
# multi-writer disks max 8 attachments; only Hyperdisk Balanced on C3 metal may be multi-writer.

locals {
  pd           = try(local.infra.pd_csi, { enabled = false, key_json = "", zones = [] })
  pd_enabled   = try(local.pd.enabled, false)
  pd_docs      = local.pd_enabled ? [for d in split("\n---\n", file("${path.module}/manifests/pd-csi-v1.29.1.yaml")) : d if length(regexall("(?m)^kind:", d)) > 0] : []
  pd_manifests = { for d in local.pd_docs : "${yamldecode(d).kind}/${yamldecode(d).metadata.name}" => d }
  pd_zones     = local.pd_enabled ? toset(local.pd.zones) : toset([])
}

resource "kubernetes_namespace_v1" "pd_csi" {
  count = local.pd_enabled ? 1 : 0
  metadata {
    name = "gce-pd-csi-driver"
  }
}

resource "kubernetes_secret_v1" "pd_csi_sa" {
  count = local.pd_enabled ? 1 : 0
  metadata {
    name      = "cloud-sa"
    namespace = kubernetes_namespace_v1.pd_csi[0].metadata[0].name
  }
  data = { "cloud-sa.json" = local.pd.key_json }
}

resource "kubectl_manifest" "pd_csi" {
  for_each          = local.pd_manifests
  yaml_body         = each.value
  server_side_apply = true
  wait_for_rollout  = false
  depends_on        = [kubernetes_secret_v1.pd_csi_sa]
}

# One StorageClass per zone that has nodes: a zonal disk can only attach to instances in its own zone.
resource "kubernetes_storage_class_v1" "hyperdisk_rwx" {
  for_each = local.pd_zones
  metadata {
    name = "hyperdisk-rwx-${each.key}"
    annotations = {
      description = "GCE Hyperdisk Balanced via PD CSI, multi-writer Block (RWX). Not supported by Google outside GKE."
      # Harvester syncs these into the CDI StorageProfile: images and VM disks are created RWX Block => migratable.
      "cdi.harvesterhci.io/storageProfileVolumeModeAccessModes" = jsonencode({ Block = ["ReadWriteMany"] })
      "cdi.harvesterhci.io/storageProfileCloneStrategy"         = "snapshot"
      "cdi.harvesterhci.io/storageProfileVolumeSnapshotClass"   = "pd-snapshot"
    }
  }
  storage_provisioner    = "pd.csi.storage.gke.io"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "Immediate"
  allow_volume_expansion = true
  # No provisioned-iops/throughput: Hyperdisk Balanced caps IOPS at 500/GiB, so a fixed value breaks small disks.
  parameters = { type = "hyperdisk-balanced" }
  allowed_topologies {
    match_label_expressions {
      key    = "topology.gke.io/zone"
      values = [each.key]
    }
  }
  depends_on = [kubectl_manifest.pd_csi, kubectl_manifest.pd_snapshot_class]
}

resource "kubectl_manifest" "pd_snapshot_class" {
  count             = local.pd_enabled ? 1 : 0
  server_side_apply = true
  yaml_body = yamlencode({
    apiVersion     = "snapshot.storage.k8s.io/v1"
    kind           = "VolumeSnapshotClass"
    metadata       = { name = "pd-snapshot" }
    driver         = "pd.csi.storage.gke.io"
    deletionPolicy = "Delete"
  })
  depends_on = [kubectl_manifest.pd_csi]
}


locals {
  pd_csi_driver_config = local.pd_enabled ? {
    "pd.csi.storage.gke.io" = { volumeSnapshotClassName = "pd-snapshot", backupVolumeSnapshotClassName = "pd-snapshot" }
  } : {}
}
