# Stage 2: storage, networks, images and VMs inside Harvester

Runs against the cluster built by `../infra`. It reads the kubeconfig that `../infra/scripts/post-install.sh`
wrote and stage 1's outputs from `../infra/terraform.tfstate` (change `infra_state` if you moved stage 1 to a GCS
backend), so both stages always agree on MTU, keys and disks.

Providers: `harvester/harvester` (settings, images, StorageClass, SSH key), `hashicorp/kubernetes`,
`alekc/kubectl` (server-side apply for VMs, CRs and vendored manifests) and `hashicorp/helm` (Trident).

## What it creates

| File | Resources |
|---|---|
| `storage.tf` | provisions stage 1's data disks into Longhorn, matched by **WWN** |
| `main.tf` | `auto-disk-provision-paths` kept empty, `replicated` StorageClass (min(3, nodes) replicas), Longhorn over-provisioning 200%, Kube-OVN subnet + NetworkAttachmentDefinition at the overlay MTU, the egress workaround DaemonSet, cloud images, SSH key, `vm_count` VMs |
| `netapp.tf` | Trident (Helm), NetApp Volumes backend, `gcnv-flex` StorageClass, `trident-snapshot` VolumeSnapshotClass, Harvester `csi-driver-config` |
| `pd-csi.tf` | (if `pd_csi`) GCE PD CSI driver, one `hyperdisk-rwx-<zone>` StorageClass per zone, `pd-snapshot` VolumeSnapshotClass |

## Storage details

**Longhorn data disks.** Do not use Harvester's `auto-disk-provision-paths` with a glob on GCE. Every Hyperdisk,
including volumes a CSI driver attaches later, shows up as `/dev/nvme0nX` on the same controller with serial
`nvme_card-pd`, so a `/dev/nvme*` glob makes Harvester format CSI volumes as Longhorn disks (that is exactly what
happened during testing). The only stable identity is the namespace EUI, which GCE derives from the disk ID;
`storage.tf` provisions exactly those block devices.

**Third-party StorageClasses.** Harvester v1.10 rejects a StorageClass for a non-Longhorn provisioner unless it
carries `cdi.harvesterhci.io/storageProfileVolumeModeAccessModes`. Harvester then syncs it (plus clone strategy and
snapshot class) into the CDI StorageProfile, so images imported with `backend: cdi` and VM disks get the right mode:

| StorageClass | Mode | Live migration |
|---|---|---|
| `gcnv-flex` (Trident, NFS) | `{"Filesystem":["ReadWriteMany"]}` | any node, across regions |
| `hyperdisk-rwx-<zone>` (PD CSI) | `{"Block":["ReadWriteMany"]}` | nodes in that zone; give VMs a `topology.gke.io/zone` affinity |

**Images on third-party storage.** Use `backend: cdi` and `targetStorageClassName`, for example:

```yaml
apiVersion: harvesterhci.io/v1beta1
kind: VirtualMachineImage
metadata: {name: ubuntu-2404-gcnv, namespace: default}
spec:
  displayName: ubuntu-24.04-gcnv
  sourceType: download
  backend: cdi
  targetStorageClassName: gcnv-flex
  url: https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img
```

**NetApp Volumes.** New Flex pools must be **Flex Unified** (Flex File creation ended 2026-09-15); a zonal Flex pool
uses the zone as its `location`. Trident's export rule allows only the node subnets. The pool's performance (1 TiB
default: 1,024 IOPS / 64 MiB/s) is the VM disk ceiling; raise it with custom performance on the pool.

**GCE PD CSI (optional, not supported by Google outside GKE).** `manifests/pd-csi-v1.29.1.yaml` is upstream
v1.29.1 with four Harvester changes listed in its header: official image (the release overlay points at a private
image), no control-plane anti-affinity (all three Harvester nodes are control-plane nodes), taint-controller
metrics port moved off 8081 (flanneld), no Windows DaemonSet. Hyperdisk Balanced multi-writer works on C3 metal
(GCP allows multi-writer on bare metal only for Hyperdisk Balanced on C3). Small disks are limited to 500 IOPS per
GiB, so the StorageClass doesn't fix IOPS.

## VMs

`harvester_virtualmachine` (provider v1.9.1) can't read back VMs on overlay networks in Harvester v1.10, which
switches their NICs to the `managedTap` binding ("unsupported type found on network overlay"). VMs are therefore
plain KubeVirt manifests applied with `kubectl_manifest`, using Harvester's `volumeClaimTemplates` annotation to
create the root disk from an image, the same mechanism the UI uses. Set `vm_count`, `vm` (cpu, memory, disk,
prefix, `stress`) and `images` as needed.

## Variables

| Variable | Default |
|---|---|
| `kubeconfig`, `infra_state` | `../infra/kubeconfig.yaml`, `../infra/terraform.tfstate` |
| `namespace` | `default` |
| `overlay` | `{ name = "vm-overlay", cidr = "172.20.20.0/24", dns = "8.8.8.8" }` |
| `overlay_egress_fix` | `true` (Harvester v1.10 RC workaround, see the main README) |
| `images` | Ubuntu 24.04, openSUSE Leap 15.6, Debian 13 (`display_name` must be a valid label value) |
| `vm_count`, `vm` | 24; 4 vCPU, 8Gi, 40Gi |
| `longhorn_overprovisioning_percent` | 200 |
| `trident_chart_version` | `100.2610.2` (Trident 26.10.2) |
| `auto_disk_provision_paths` | `""` (keep it empty) |
