terraform {
  required_version = ">= 1.5"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.0, < 8.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }

  # State holds the cluster token and passwords. For shared use, keep it in a
  # private GCS bucket instead of the local file:
  # backend "gcs" {
  #   bucket = "<your-tf-state-bucket>"
  #   prefix = "harvester-gcp"
  # }
}

provider "google" {
  project = var.project
}
