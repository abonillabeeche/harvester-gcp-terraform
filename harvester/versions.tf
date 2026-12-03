terraform {
  required_version = ">= 1.5"

  required_providers {
    harvester = {
      source  = "harvester/harvester"
      version = "~> 1.9"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.38"
    }
    # Server-side apply for objects that may already exist (CDI StorageProfiles) and multi-doc vendor manifests.
    kubectl = {
      source  = "alekc/kubectl"
      version = "~> 2.1"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }
  }
}

# Stage 1 (../infra) wrote the kubeconfig via scripts/post-install.sh.
provider "harvester" {
  kubeconfig = var.kubeconfig
}

provider "kubernetes" {
  config_path = var.kubeconfig
}

provider "helm" {
  kubernetes = {
    config_path = var.kubeconfig
  }
}

provider "kubectl" {
  config_path      = var.kubeconfig
  load_config_file = true
}

# Read MTU, node count and SSH key from stage 1, so the two stages can't disagree.
data "terraform_remote_state" "infra" {
  backend = "local"
  config = {
    path = var.infra_state
  }
}
