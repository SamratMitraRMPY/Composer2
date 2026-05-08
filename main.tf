terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
    google-beta = {
      source  = "hashicorp/google-beta"
      version = "~> 5.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

provider "google-beta" {
  project = var.project_id
  region  = var.region
}

# ── VPC & Subnet ──────────────────────────────────────────────────────────────
resource "google_compute_network" "composer_vpc" {
  name                    = "composer-vpc"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "composer_subnet" {
  name                     = "composer-subnet"
  ip_cidr_range            = "10.0.0.0/20"
  region                   = var.region
  network                  = google_compute_network.composer_vpc.id
  private_ip_google_access = true # Required for Composer 2

  # Composer 2 requires secondary ranges for pods & services
  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = "10.1.0.0/16"
  }
  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = "10.2.0.0/20"
  }
}

# ── Service Account ───────────────────────────────────────────────────────────
resource "google_service_account" "composer_sa" {
  account_id   = "composer-sa"
  display_name = "Composer 2 Service Account"
}

resource "google_project_iam_member" "composer_worker" {
  project = var.project_id
  role    = "roles/composer.worker"
  member  = "serviceAccount:${google_service_account.composer_sa.email}"
}

# ── FIX: Composer v2 Service Agent IAM ───────────────────────────────────────
# Retrieves the project number so we can construct the Composer service agent
# address without hardcoding it.
data "google_project" "project" {
  project_id = var.project_id
}

# roles/composer.ServiceAgentV2Ext is NOT automatically granted on all projects.
# Without it the service agent lacks iam.serviceAccounts.getIamPolicy /
# setIamPolicy and environment creation fails with a 400 failedPrecondition.
resource "google_project_iam_member" "composer_service_agent_v2_ext" {
  project = var.project_id
  role    = "roles/composer.ServiceAgentV2Ext"
  member  = "serviceAccount:service-${data.google_project.project.number}@cloudcomposer-accounts.iam.gserviceaccount.com"
}

# Base service agent role — usually auto-granted when the API is enabled,
# but declared here so Terraform can verify / repair it if it drifts.
resource "google_project_iam_member" "composer_service_agent" {
  project = var.project_id
  role    = "roles/composer.serviceAgent"
  member  = "serviceAccount:service-${data.google_project.project.number}@cloudcomposer-accounts.iam.gserviceaccount.com"
}

# ── Composer 2 Environment ────────────────────────────────────────────────────
resource "google_composer_environment" "composer2" {
  provider = google-beta
  name     = var.environment_name
  region   = var.region
  project  = var.project_id

  # Ensure both service agent roles are in place before creation starts
  depends_on = [
    google_project_iam_member.composer_service_agent_v2_ext,
    google_project_iam_member.composer_service_agent,
  ]

  config {
    software_config {
      image_version = "composer-2.9.7-airflow-2.9.3"

      env_variables = {
        ENVIRONMENT = "sandbox"
      }

      pypi_packages = {
        apache-beam = "==2.61.0"
        pymssql     = "==2.3.2"
        pandas      = "==2.2.3"
      }
    }

    node_config {
      network         = google_compute_network.composer_vpc.id
      subnetwork      = google_compute_subnetwork.composer_subnet.id
      service_account = google_service_account.composer_sa.email

      ip_allocation_policy {
        cluster_secondary_range_name  = "pods"
        services_secondary_range_name = "services"
      }
    }

    workloads_config {
      scheduler {
        cpu        = 1
        memory_gb  = 2
        storage_gb = 5
        count      = 2
      }
      web_server {
        cpu        = 1
        memory_gb  = 2
        storage_gb = 5
      }
      worker {
        cpu        = 2
        memory_gb  = 4
        storage_gb = 10
        min_count  = 1
        max_count  = 3
      }
    }
  }
}
