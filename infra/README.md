# Stage 1: GCP infrastructure and unattended Harvester install

Creates everything in Google Cloud and lets every node install Harvester by itself.

## What gets created

| Resource | Notes |
|---|---|
| `google_compute_network` `<name>-net` | custom subnets, **MTU from `var.mtu` (8896)** |
| subnet per region in `subnets` | primary range for nodes, secondary range `vips` for the cluster VIP |
| firewall `<name>-admin` / `<name>-internal` | 22/443/6443 from `admin_cidrs`; everything between node and VIP ranges |
| `<name>-boot` (e2-medium, openSUSE Leap) | downloads + sha512-verifies the Harvester ISO, kernel, initrd, rootfs; serves them and the per-node install configs on a random path over the internal network; a timer publishes configs for nodes added later |
| `<name>-<node>` (metal) | openSUSE Leap image (`bootstrap_image`), Hyperdisk Balanced boot disk, `on_host_maintenance = TERMINATE`; first node carries the VIP alias IP |
| data disks | `data_disks` Hyperdisks per node, hot-attached with `google_compute_attached_disk` (never recreates a node) |
| NetApp Volumes (optional) | Private Service Access range + peering, Flex Unified storage pool, Trident service account (`roles/netapp.admin`) + key |
| PD CSI identity (optional) | service account, custom role (instance get, attach/detach disk, disk get), `compute.storageAdmin`, `iam.serviceAccountUser`, key |

## What a node does on first boot (`templates/node-startup.sh.tftpl`)

1. Checks UEFI and that `kexec` is allowed.
2. Computes the NIC name the Harvester kernel will use (`udevadm test-builtin net_id`: onboard > slot > path) and
   compares it with `nodes[].nic_name`.
3. Finds its boot disk's PCI path (`/dev/disk/by-path/…`) and passes it to the installer as
   `harvester.install.device` (kernel arguments override the config file). On GCE metal every Hyperdisk is a
   namespace of one controller and the numbering follows attach order: with a data disk attached at create time the
   boot disk came up as `nvme0n2`.
4. Compares the fabric MTU from the metadata server with `var.mtu`.
5. Waits for the boot server, then (joiners only) for `https://<VIP>/ping`.
6. Loads the Harvester kernel/initrd with `kexec` and switches to the unattended installer.

Progress shows on the serial console with the prefix `HV-KEXEC` (`terraform output watch`). If a check fails the
node stops before touching the disk and prints the fix.

## Variables

| Variable | Default | Meaning |
|---|---|---|
| `project` | – | GCP project ID |
| `name` | `hv` | prefix for all resource names |
| `admin_cidrs` | – | who may reach 22/443/6443 on the public IPs |
| `ssh_public_key`, `ssh_user` | –, `hvadmin` | key for the openSUSE bootstrap phase and Harvester's `rancher` user |
| `bootstrap_image` | `opensuse-cloud/opensuse-leap` | image nodes and the boot server start from; needs UEFI + IDPF; avoid premium (license-billed) images |
| `harvester_version` | `v1.10.0-rc4` | release tag on releases.rancher.com |
| `mtu` | `8896` | VPC MTU (1300–8896), also the Harvester management MTU |
| `zone`, `machine_type` | `europe-west1-b`, `c3-highcpu-192-metal` | defaults for nodes |
| `nodes` | 2 nodes | ordered list; first creates the cluster. Per node: `name`, `host`, optional `zone`, `machine_type`, `nic_name` (`enp5s0f0`), `install_device`, `disk_size_gb` (1000) |
| `subnets` | europe-west1 | one entry per region used by nodes |
| `data_disks` | `[]` | e.g. `[{ size_gb = 500 }]`; optional `type`, `iops`, `throughput` |
| `netapp` | off | `{ enabled, service_level = "FLEX", capacity_gib = 1024, zone, psa_range }` |
| `pd_csi` | `false` | identity for the GCE PD CSI driver (not supported by Google outside GKE) |
| `persistent_partition_size` | `150Gi` | Harvester COS_PERSISTENT size; Longhorn gets the rest of the boot disk |

## Outputs used by stage 2

`ssh_public_key`, `overlay_mtu`, `nodes`, `data_disk_wwns` (NVMe EUI of each data disk:
`eui.` + GCE disk id in hex + 16 zeros), `netapp` and `pd_csi` (sensitive, include service-account keys).

## Scripts

- `scripts/find-capacity.sh <project> <machine-type> <count> <zone>...` probes zones with a reservation and holds
  the first one that works; `--release <zone>` deletes it.
- `scripts/post-install.sh` waits for the UI, writes `kubeconfig.yaml`, claims the admin account
  (`terraform output -raw ui_password`), pins `server-url` to the VIP, removes the served configs of joined nodes,
  enables Kube-OVN and adds a 2-replica StorageClass on 2-node clusters. Safe to rerun, for example after adding a
  node.

## Adding a node later

Add it to `nodes` (and its region to `subnets`), probe capacity in that zone, `terraform apply`. The boot server
publishes its config automatically; the node waits for the VIP and joins. Rerun `scripts/post-install.sh`
afterwards.

## Notes

- Secrets (cluster token, OS password, service-account keys) live in the Terraform state and in the boot server's
  metadata until post-install removes the served copies. Use a private GCS backend on shared projects.
- The VIP alias doesn't move if node 1 is lost (alias IPs belong to one instance).
- The non-metal path (`machine_type` without `-metal` turns on nested virtualization) is not tested.
