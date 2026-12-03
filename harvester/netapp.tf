# Optional: NetApp Trident + Google Cloud NetApp Volumes (NFS) StorageClass for VM disks.
# Turned on by stage 1's `netapp = { enabled = true }`. VM disks are RWX Filesystem volumes (disk.img on NFS),
# which KubeVirt can live-migrate between any nodes that reach the pool (the VPC is global).

variable "trident_chart_version" {
  description = "netapp-trident/trident-operator Helm chart version (100.2610.2 = Trident 26.10.2)."
  type        = string
  default     = "100.2610.2"
}

locals {
  na         = try(local.infra.netapp, { enabled = false })
  na_enabled = try(local.na.enabled, false)
  na_key     = local.na_enabled ? jsondecode(local.na.key_json) : {}
}

resource "helm_release" "trident" {
  count            = local.na_enabled ? 1 : 0
  name             = "trident"
  namespace        = "trident"
  create_namespace = true
  repository       = "https://netapp.github.io/trident-helm-chart"
  chart            = "trident-operator"
  version          = var.trident_chart_version
  wait             = true
  timeout          = 600
}

# Private key parts of the service account key live in a Secret; the rest goes in the backend's apiKey.
resource "kubernetes_secret_v1" "trident_gcnv" {
  count = local.na_enabled ? 1 : 0
  metadata {
    name      = "gcnv-credentials"
    namespace = "trident"
  }
  data = {
    private_key_id = local.na_key.private_key_id
    private_key    = local.na_key.private_key
  }
  depends_on = [helm_release.trident]
}

resource "kubectl_manifest" "trident_backend" {
  count             = local.na_enabled ? 1 : 0
  server_side_apply = true
  yaml_body = yamlencode({
    apiVersion = "trident.netapp.io/v1"
    kind       = "TridentBackendConfig"
    metadata   = { name = "gcnv", namespace = "trident" }
    spec = {
      version           = 1
      storageDriverName = "google-cloud-netapp-volumes"
      backendName       = "gcnv"
      projectNumber     = local.na.project_number
      location          = local.na.location
      serviceLevel      = local.na.service_level
      network           = local.na.network
      storagePools      = [local.na.pool]
      nasType           = "nfs"
      apiKey = {
        type                        = "service_account"
        project_id                  = local.na_key.project_id
        client_email                = local.na_key.client_email
        client_id                   = local.na_key.client_id
        auth_uri                    = local.na_key.auth_uri
        token_uri                   = local.na_key.token_uri
        auth_provider_x509_cert_url = local.na_key.auth_provider_x509_cert_url
        client_x509_cert_url        = local.na_key.client_x509_cert_url
      }
      credentials = { name = kubernetes_secret_v1.trident_gcnv[0].metadata[0].name }
      defaults = {
        exportRule  = local.na.export_cidrs # only the Harvester node subnets may mount
        snapshotDir = "false"
      }
    }
  })
}

resource "kubernetes_storage_class_v1" "gcnv" {
  count = local.na_enabled ? 1 : 0
  metadata {
    name = "gcnv-${local.na.service_level}"
    annotations = {
      description = "Google Cloud NetApp Volumes (${local.na.service_level}) over NFS via Trident; RWX"
      # Required by Harvester's webhook for third-party provisioners; synced into the CDI StorageProfile.
      # NFS has no block mode: VM disks are RWX Filesystem (disk.img), which KubeVirt live-migrates.
      "cdi.harvesterhci.io/storageProfileVolumeModeAccessModes" = jsonencode({ Filesystem = ["ReadWriteMany"] })
      "cdi.harvesterhci.io/storageProfileCloneStrategy"         = "snapshot"
      "cdi.harvesterhci.io/storageProfileVolumeSnapshotClass"   = "trident-snapshot"
    }
  }
  storage_provisioner    = "csi.trident.netapp.io"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "Immediate"
  allow_volume_expansion = true
  parameters = {
    backendType = "google-cloud-netapp-volumes"
    fsType      = "nfs"
  }
  depends_on = [kubectl_manifest.trident_backend, kubectl_manifest.trident_snapshot_class]
}

resource "kubectl_manifest" "trident_snapshot_class" {
  count             = local.na_enabled ? 1 : 0
  server_side_apply = true
  yaml_body = yamlencode({
    apiVersion     = "snapshot.storage.k8s.io/v1"
    kind           = "VolumeSnapshotClass"
    metadata       = { name = "trident-snapshot" }
    driver         = "csi.trident.netapp.io"
    deletionPolicy = "Delete"
  })
  depends_on = [helm_release.trident]
}

locals {
  netapp_csi_driver_config = local.na_enabled ? {
    "csi.trident.netapp.io" = { volumeSnapshotClassName = "trident-snapshot", backupVolumeSnapshotClassName = "trident-snapshot" }
  } : {}
}

# Harvester needs to know which snapshot classes to use per CSI driver (VM snapshots/backups).
resource "harvester_setting" "csi_driver_config" {
  name = "csi-driver-config"
  value = jsonencode(merge(
    {
      "driver.longhorn.io" = { volumeSnapshotClassName = "longhorn-snapshot", backupVolumeSnapshotClassName = "longhorn" }
    },
    local.pd_csi_driver_config,
    local.netapp_csi_driver_config,
  ))
}
