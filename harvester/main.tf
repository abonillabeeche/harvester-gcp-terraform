locals {
  infra       = data.terraform_remote_state.infra.outputs
  node_count  = length(local.infra.nodes)
  replicas    = min(3, local.node_count)
  overlay_mtu = local.infra.overlay_mtu
  gateway     = cidrhost(var.overlay.cidr, 1)
  provider_id = "${var.overlay.name}.${var.namespace}.ovn"
  image_keys  = sort(keys(var.images))
}

# ---------------------------------------------------------------- storage

# Automatic provisioning off (see var.auto_disk_provision_paths); data disks are provisioned by WWN in storage.tf.
resource "harvester_setting" "auto_disk" {
  name  = "auto-disk-provision-paths"
  value = var.auto_disk_provision_paths
}

resource "harvester_storageclass" "replicated" {
  name                   = "replicated"
  description            = "Longhorn, ${local.replicas} replicas (one per node up to 3)"
  allow_volume_expansion = true
  reclaim_policy         = "Delete"
  volume_binding_mode    = "Immediate"
  parameters = {
    migratable          = "true"
    numberOfReplicas    = tostring(local.replicas)
    staleReplicaTimeout = "30"
  }
}

# ---------------------------------------------------------------- network

# Created after the NAD and therefore destroyed before it: Harvester's network webhook refuses to delete a
# NAD while a Kube-OVN subnet still uses its provider.
resource "kubernetes_manifest" "overlay_subnet" {
  depends_on = [kubernetes_manifest.overlay_nad]
  manifest = {
    apiVersion = "kubeovn.io/v1"
    kind       = "Subnet"
    metadata   = { name = var.overlay.name }
    spec = {
      vpc           = "ovn-cluster"
      protocol      = "IPv4"
      cidrBlock     = var.overlay.cidr
      gateway       = local.gateway
      excludeIps    = ["${local.gateway}..${cidrhost(var.overlay.cidr, 10)}"]
      provider      = local.provider_id
      natOutgoing   = true
      enableDHCP    = true
      mtu           = local.overlay_mtu
      dhcpV4Options = "lease_time=3600,router=${local.gateway},server_id=169.254.0.254,server_mac=0a:58:a9:fe:00:fe,dns_server=${var.overlay.dns},mtu=${local.overlay_mtu}"
    }
  }
}

resource "kubernetes_manifest" "overlay_nad" {
  manifest = {
    apiVersion = "k8s.cni.cncf.io/v1"
    kind       = "NetworkAttachmentDefinition"
    metadata = {
      name      = var.overlay.name
      namespace = var.namespace
      labels    = { "network.harvesterhci.io/type" = "OverlayNetwork" }
    }
    spec = {
      config = jsonencode({
        cniVersion    = "0.3.1"
        name          = var.overlay.name
        type          = "kube-ovn"
        server_socket = "/run/openvswitch/kube-ovn-daemon.sock"
        provider      = local.provider_id
      })
    }
  }
}

# Workaround for Kube-OVN v1.17 non-primary mode (see var.overlay_egress_fix).
resource "kubernetes_daemon_set_v1" "overlay_egress" {
  count = var.overlay_egress_fix ? 1 : 0
  metadata {
    name      = "overlay-egress-masquerade"
    namespace = "kube-system"
    labels    = { app = "overlay-egress-masquerade" }
  }
  spec {
    selector {
      match_labels = { app = "overlay-egress-masquerade" }
    }
    template {
      metadata {
        labels = { app = "overlay-egress-masquerade" }
      }
      spec {
        host_network                     = true
        priority_class_name              = "system-node-critical"
        termination_grace_period_seconds = 5
        toleration {
          operator = "Exists"
        }
        container {
          name = "masquerade"
          # Same image Kube-OVN runs (already on every node); its iptables uses the nf_tables backend like the host.
          image = "docker.io/kubeovn/kube-ovn:v1.17.0"
          env {
            name  = "CIDRS"
            value = var.overlay.cidr
          }
          command = ["/bin/bash", "-c", <<-EOS
            rule() { echo "-s $1 ! -d $1 -o mgmt-br -m comment --comment overlay-egress-$1 -j MASQUERADE"; }
            cleanup() { for c in $CIDRS; do iptables -w -t nat -D POSTROUTING $(rule $c) 2>/dev/null; done; exit 0; }
            trap cleanup TERM INT
            while true; do
              for c in $CIDRS; do
                iptables -w -t nat -C POSTROUTING $(rule $c) 2>/dev/null || { iptables -w -t nat -A POSTROUTING $(rule $c) && echo "added MASQUERADE for $c"; }
              done
              sleep 30 & wait $!
            done
          EOS
          ]
          security_context {
            privileged = true
          }
          resources {
            requests = { cpu = "5m", memory = "16Mi" }
            limits   = { memory = "64Mi" }
          }
        }
      }
    }
  }
}

# ------------------------------------------------------------------ images

resource "harvester_image" "img" {
  for_each           = var.images
  name               = each.key
  namespace          = var.namespace
  display_name       = each.value.display_name
  source_type        = "download"
  url                = each.value.url
  storage_class_name = harvester_storageclass.replicated.name

  timeouts {
    create = "30m"
  }
}

# --------------------------------------------------------------------- VMs

resource "harvester_ssh_key" "key" {
  name       = "tf-key"
  namespace  = var.namespace
  public_key = local.infra.ssh_public_key
}

# VMs as plain KubeVirt manifests. harvester_virtualmachine (provider v1.9.1) creates them but then fails to read
# them back: Harvester v1.10 switches overlay NICs to the "managedTap" binding, which the provider rejects with
# "unsupported type found on network overlay".
# Root disks as Terraform-owned PVCs cloned from the image (same as the UI: image StorageClass + imageId annotation).
# Owning them means `terraform destroy` deletes them after the VMs and before the images.
resource "kubernetes_persistent_volume_claim_v1" "rootdisk" {
  count = var.vm_count
  metadata {
    name        = format("%s-%02d-rootdisk", var.vm.prefix, count.index + 1)
    namespace   = var.namespace
    annotations = { "harvesterhci.io/imageId" = "${var.namespace}/${local.image_keys[count.index % length(local.image_keys)]}" }
  }
  spec {
    access_modes       = ["ReadWriteMany"]
    volume_mode        = "Block"
    storage_class_name = harvester_image.img[local.image_keys[count.index % length(local.image_keys)]].volume_storage_class_name
    resources {
      requests = { storage = var.vm.disk }
    }
  }
  wait_until_bound = false
}

resource "kubectl_manifest" "vm" {
  count             = var.vm_count
  server_side_apply = true
  wait_for_rollout  = false
  wait              = true # on destroy, wait until the VM (and its pod's overlay IP) is really gone
  yaml_body = yamlencode({
    apiVersion = "kubevirt.io/v1"
    kind       = "VirtualMachine"
    metadata = {
      name      = format("%s-%02d", var.vm.prefix, count.index + 1)
      namespace = var.namespace
      labels    = { "tf-image" = local.image_keys[count.index % length(local.image_keys)] }
    }
    spec = {
      runStrategy = "RerunOnFailure"
      template = {
        metadata = { labels = { "harvesterhci.io/vmName" = format("%s-%02d", var.vm.prefix, count.index + 1) } }
        spec = {
          evictionStrategy = "LiveMigrate"
          hostname         = format("%s-%02d", var.vm.prefix, count.index + 1)
          domain = {
            machine   = { type = "q35" }
            cpu       = { cores = var.vm.cpu, sockets = 1, threads = 1 }
            memory    = { guest = var.vm.memory }
            resources = { limits = { cpu = tostring(var.vm.cpu), memory = var.vm.memory } }
            devices = {
              disks = [
                { name = "rootdisk", bootOrder = 1, disk = { bus = "virtio" } },
                { name = "cloudinit", disk = { bus = "virtio" } },
              ]
              interfaces = [{ name = "overlay", model = "virtio", bridge = {} }]
            }
          }
          networks = [{ name = "overlay", multus = { networkName = "${var.namespace}/${var.overlay.name}" } }]
          volumes = [
            { name = "rootdisk", persistentVolumeClaim = { claimName = kubernetes_persistent_volume_claim_v1.rootdisk[count.index].metadata[0].name } },
            { name = "cloudinit", cloudInitNoCloud = { userData = templatefile("${path.module}/templates/user-data.yaml.tftpl", {
              ssh_public_key = local.infra.ssh_public_key
              stress         = var.vm.stress
              cpu            = var.vm.cpu
            }) } },
          ]
        }
      }
    }
  })
  # Harvester/KubeVirt mutate the spec (NIC binding, MAC, defaults): don't fight them on every plan.
  ignore_fields = [
    "spec.template.spec.domain.devices.interfaces",
    "spec.template.spec.domain.firmware",
    "spec.template.spec.domain.features",
    "metadata.annotations",
  ]
  depends_on = [kubernetes_manifest.overlay_subnet, kubernetes_daemon_set_v1.overlay_egress]
}

# Longhorn counts the full size of every thin volume against a disk. With 3 replicas of many VM disks, 100%
# marks disks "not schedulable" (DiskPressure) long before they fill up. 200% is a common setting for thin
# VM disks; watch actual usage on the dashboard.
resource "kubectl_manifest" "longhorn_overprovisioning" {
  server_side_apply = true
  force_conflicts   = true
  apply_only        = true # built-in Longhorn setting: may be modified, never deleted (webhook refuses)
  yaml_body = yamlencode({
    apiVersion = "longhorn.io/v1beta2"
    kind       = "Setting"
    metadata   = { name = "storage-over-provisioning-percentage", namespace = "longhorn-system" }
    value      = tostring(var.longhorn_overprovisioning_percent)
  })
}
