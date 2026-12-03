# SUSE Virtualization (Harvester) on Google Cloud bare metal, with Terraform

Two Terraform stages that build a Harvester cluster on Google Compute Engine bare-metal instances
(`c3-highcpu-192-metal`) and fill it with storage, networks, images and VMs, with no manual steps on the nodes.

- **`infra/`, stage 1 (GCP):** VPC with jumbo MTU, firewall, a boot server, the metal nodes, Hyperdisk data
  disks, an optional Google Cloud NetApp Volumes pool and service accounts. Every node installs Harvester by itself
  (openSUSE Leap instance → `kexec` → unattended installer) from a GCE startup script.
- **`harvester/`, stage 2 (inside Harvester):** Longhorn data disks, a Kube-OVN overlay network for VMs, cloud
  images, NetApp Trident with an RWX StorageClass, an optional GCE PD CSI driver, and a batch of VMs.

Tested 2026-12-03 with Harvester **v1.10.0-rc4** on 3 × `c3-highcpu-192-metal` (two in europe-west1-b, one in
europe-west4-b), from a fresh clone of this repo with the openSUSE Leap bootstrap: `kexec` to three Ready nodes in
**25 minutes**; stage 2 (98 resources) in one apply; live migration verified inside the guest on all three storage
options (Longhorn and NetApp Volumes across regions); `terraform destroy` of both stages leaves nothing behind.

```mermaid
flowchart LR
  subgraph GCP["Google Cloud project (global VPC, MTU 8896)"]
    boot["boot server<br/>e2-medium<br/>nginx: ISO, kernel, configs"]
    subgraph z1["europe-west1-b"]
      n1["hv-1 c3 metal<br/>holds VIP (alias IP)"]
      n2["hv-2 c3 metal"]
      gcnv[("NetApp Volumes<br/>Flex Unified pool")]
    end
    subgraph z2["europe-west4-b"]
      n3["hv-3 c3 metal"]
    end
  end
  boot -- "kexec + install over HTTP" --> n1 & n2 & n3
  n2 & n3 -- "join via VIP" --> n1
  n1 & n2 & n3 -- "NFS (Trident)" --> gcnv
```

## Why it works this way

GCE has no way to boot your own ISO or iPXE image on bare metal. It boots its own images, and those boot **UEFI**
on C3 metal. Each node therefore starts as an **openSUSE Leap** instance (Google's `opensuse-cloud/opensuse-leap`
image: UEFI, the IDPF NIC driver, no premium license), checks itself and `kexec`s straight into the Harvester
installer with an unattended config, all from its startup script. Avoid premium images such as on-demand SLES for
this step: GCE keeps the image license on the boot disk, so it would keep billing after Harvester replaces the OS. The checks protect against the mistakes that
cost time when this was done by hand:

| Lesson | How the code handles it |
|---|---|
| VPC MTU only reaches an instance when it **starts** (reboot and reset don't apply it; stopping metal can lose the host) | Network created at `mtu = 8896`; the same value goes into Harvester's management interface; nodes refuse to install if their fabric MTU differs |
| GCE MAC = `42:01` + the IPv4 address in hex | IPs are pinned, so each node's install config (with `hwAddr`) is rendered before the node exists |
| `/32` DHCP lease with an on-link gateway | Harvester management interface uses `method: dhcp` |
| The cluster VIP needs an address GCE routes | VIP is a GCE alias IP on node 1 |
| Joining nodes must talk to the VIP, not a public IP | Join configs use `https://<VIP>:443`; nodes 2+ wait for the VIP to answer before they `kexec` |
| All Hyperdisks are namespaces of one NVMe controller; `nvme0nX` numbering follows attach order | Install target pinned by PCI path; data disks matched by WWN, never by name or glob |
| Wrong NIC name or disk means a broken install | Node computes both and aborts with a message on the serial console (`HV-KEXEC`) |
| Metal capacity is scarce and there is no capacity API | `infra/scripts/find-capacity.sh` probes zones with a reservation and holds what it finds |

## Dependencies

On the machine that runs Terraform (tested on macOS; Linux works the same):

| Tool | Version | Used for |
|---|---|---|
| [Terraform](https://developer.hashicorp.com/terraform/install) | ≥ 1.5 | both stages (providers: `google` ≥ 6, `random`, `harvester/harvester` 1.9, `kubernetes`, `alekc/kubectl`, `helm`) |
| [Google Cloud CLI](https://cloud.google.com/sdk/docs/install) (`gcloud`) | recent | auth, capacity probe, serial console |
| `kubectl` | ≥ 1.30 | post-install and checks |
| `ssh`, `curl`, `python3`, `bash` | any | post-install script |
| [`virtctl`](https://kubevirt.io/user-guide/user_workloads/virtctl_client_tool/) | optional | consoles, migrations by hand |

In the Google Cloud project:

- **APIs:** `compute.googleapis.com`; with NetApp Volumes also `netapp.googleapis.com` and
  `servicenetworking.googleapis.com` (`gcloud services enable …`).
- **Quota:** `C3_CPUS` in the target region (default 500 = two 192-vCPU metal nodes per region).
- **Permissions for the person running Terraform:** Compute Admin, Service Account Admin + Key Admin, Project IAM
  Admin (for the service accounts stage 1 creates), NetApp Admin and Service Networking Admin if NetApp is on.

## Quick start

```bash
git clone https://github.com/abonillabeeche/harvester-gcp-terraform && cd harvester-gcp-terraform/infra
gcloud auth login && gcloud auth application-default login     # Terraform uses Application Default Credentials
cp terraform.tfvars.example terraform.tfvars                     # project, admin_cidrs, ssh key, nodes, storage

# 1. Find (and hold) metal capacity: tries each zone in order, checks quota first
scripts/find-capacity.sh <project> c3-highcpu-192-metal 2 europe-west1-b europe-west1-c europe-west4-b us-central1-a
#   europe-west1-b: RESERVED 2 x c3-highcpu-192-metal as 'hv-capacity'

# 2. Build. Nodes install themselves: a few minutes to boot openSUSE, ~14 min installer, joiners ~13 min after node 1.
terraform init
terraform apply -var zone=europe-west1-b
scripts/find-capacity.sh --release europe-west1-b                # the instances now hold the capacity
terraform output watch                                           # serial-console one-liners per node

# 3. Finish: wait for the UI, claim admin, pin server-url to the VIP, remove served configs, enable Kube-OVN
scripts/post-install.sh                                          # writes ./kubeconfig.yaml
terraform output ui_url && terraform output -raw ui_password

# 4. Stage 2: storage, overlay network, images, VMs
cd ../harvester && terraform init && terraform apply
```

### Finding available instances

There is no API that says where metal is in stock. A create call fails with
`ZONE_RESOURCE_POOL_EXHAUSTED_WITH_DETAILS` (`reason: resource_availability` = offered but full,
`configuration_availability` = not offered right now). `find-capacity.sh` asks the same question with a
**specific reservation** instead of a VM: it answers in seconds, boots nothing, and holds the capacity until
Terraform's instances consume it (they do automatically).

```console
$ gcloud compute machine-types list --filter="name~metal" --format="value(name,zone)" | grep c3-highcpu
$ scripts/find-capacity.sh my-project c3-highcpu-192-metal 1 europe-west4-b europe-west4-c
europe-west4-b: RESERVED 1 x c3-highcpu-192-metal as 'hv-capacity'
next: terraform apply -var zone=europe-west4-b ; then scripts/find-capacity.sh --release europe-west4-b
```

A reservation bills like the instances it holds; release it if you don't apply soon.

## Storage options

| | Longhorn on Hyperdisk | NetApp Volumes (Trident, NFS) | Hyperdisk RWX (PD CSI) ⚠️ |
|---|---|---|---|
| Enabled by | always (`data_disks`) | `netapp = { enabled = true }` | `pd_csi = true` |
| VM disk | RWX Block, replicated by Longhorn | RWX Filesystem (`disk.img` on NFS) | RWX Block, Hyperdisk Balanced multi-writer |
| Live migration | ✅ any node, also across regions (tested 10 s) | ✅ any node, **also across regions** (tested 10 s, 3/500 pings lost) | ✅ within one zone (tested 4 s, 4/400 pings lost) |
| fio 4k random read / write, QD32 | 5,625 / 2,218 IOPS | 1,022 / 1,022 IOPS (pool limit) | 3,000 / 3,000 IOPS (disk limit) |
| fio 1M sequential read / write, QD8 | 686 / 437 MB/s | 64 / 64 MB/s (pool limit) | 140 / 140 MB/s (disk limit) |
| Supported | Harvester's built-in storage | Google service + NetApp's driver | **Not supported by Google outside GKE** |

fio ran inside a 4 vCPU / 8 GiB Ubuntu VM with direct I/O on a 4 GiB file. NetApp and Hyperdisk numbers sit exactly
on their provisioned limits: a 1 TiB Flex Unified pool starts at 1,024 IOPS / 64 MiB/s and a 20 GiB Hyperdisk
Balanced volume at 3,000 IOPS / 140 MiB/s. Both scale with provisioned performance, so treat these as baselines,
not ceilings.

Details: [harvester/README.md](harvester/README.md).

## Networking

- One vNIC per C3 metal node, jumbo frames end to end: NIC and `mgmt-br` at 8896, Kube-OVN at 8846, overlay subnet
  at 8796. VM-to-VM over the jumbo overlay measured 15.5–16.8 Gbit/s between two 2 vCPU VMs (10.3 Gbit/s at
  MTU 1400); host-to-host iperf3 reached 33 Gbit/s on one stream and 96 Gbit/s on 16 (MTU 1500 run).
- GCE routes by IP and drops foreign MACs, so VM networks are **Kube-OVN overlays**. VLAN/bridged VM networks,
  Harvester Storage Network and VM Migration Network don't apply here.
- The VIP is internal; the UI is reached through node 1's public IP, limited to `admin_cidrs`.

> [!NOTE]
> **Release-candidate workaround.** In Harvester v1.10.0-rc4, Kube-OVN v1.17 runs as a secondary CNI and does not
> program `natOutgoing` NAT, so overlay VMs can't reach the internet
> ([harvester#12512](https://github.com/harvester/harvester/issues/12512)). Stage 2 deploys a small DaemonSet that
> adds a MASQUERADE rule for the overlay CIDR on every node (`overlay_egress_fix = true`). Remove it once a fixed
> release ships.

## Costs (on demand, Dec 2026)

- `c3-highcpu-192-metal`: about $9–10 per node-hour; Hyperdisk Balanced boot (1 TB) and data disks extra.
- Boot server `e2-medium`: a few cents per hour.
- NetApp Volumes Flex Unified: billed per provisioned GiB (1 TiB minimum) plus any custom performance; see
  [pricing](https://cloud.google.com/netapp/volumes/pricing). Pool creation took 19 minutes.
- Capacity reservations bill like the VMs they hold.

## Tear down

```bash
cd harvester && terraform destroy     # VMs, images, Trident volumes (deletes NetApp volumes), drivers
cd ../infra  && terraform destroy     # instances, disks, NetApp pool, peering, network, service accounts
gcloud compute reservations list      # nothing should be left
```

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `ZONE_RESOURCE_POOL_EXHAUSTED_WITH_DETAILS` | metal stockout | `find-capacity.sh` with more zones/regions |
| `Quota 'C3_CPUS' exceeded` | 500 vCPU per region | another region, or a quota increase |
| Serial console shows `HV-KEXEC … ABORT` | pre-flight check failed (NIC name, MTU, boot server) | fix the variable named in the message, `terraform apply`, then `gcloud compute instances reset <node>`; the script reruns |
| Joining node loops on "verify CA necessity" | `server-url` points somewhere nodes can't reach | `post-install.sh` pins it to the VIP; or set it back and `systemctl restart rancherd` on the joiner |
| Longhorn disk "not schedulable" while nearly empty | thin volumes counted at full size | stage 2 sets over-provisioning to 200% (`longhorn_overprovisioning_percent`) |
| StorageClass rejected: `missing annotation cdi.harvesterhci.io/storageProfileVolumeModeAccessModes` | Harvester v1.10 requires it for third-party provisioners | the stage 2 classes set it (RWX Block / RWX Filesystem) |

## Layout

```
infra/       stage 1: network, boot server, nodes, data disks, NetApp pool, service accounts
  scripts/   find-capacity.sh, post-install.sh
  templates/ node + boot-server startup scripts, Harvester install config
harvester/   stage 2: Longhorn disks, overlay, images, VMs, Trident + NetApp, optional PD CSI
  manifests/ PD CSI v1.29.1, patched for Harvester (see header)
```

## License

Apache-2.0
