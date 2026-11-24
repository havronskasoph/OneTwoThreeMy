# Meetings App core on Google Cloud (Lab 9): Cloud SQL for PostgreSQL, the API on Cloud Run, the image
# in Artifact Registry, the database password in Secret Manager, the site on Firebase Hosting.
# Sign-in (Cognito), the weekly report and the agenda parser stay on AWS (infra/). See
# docs/adr/0008-google-cloud.md.
#
# Its own state, in its own HCP Terraform workspace, so that one plan can never touch both clouds.
# Runs get short-lived Google credentials through Workload Identity Federation (gcp/bootstrap/);
# there is no service account key anywhere. From a laptop, `gcloud auth application-default login`
# gives Terraform the same kind of short-lived token for your own account.

terraform {
  required_version = ">= 1.10"

  cloud {
    organization = "ooad-havronskasoph"
    workspaces {
      name = "meetings-gcp"
    }
  }

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }
    # Firebase project and Hosting site resources exist only in the beta provider.
    google-beta = {
      source  = "hashicorp/google-beta"
      version = "~> 8.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region

  default_labels = local.labels
}

provider "google-beta" {
  project = var.project_id
  region  = var.region

  # The Firebase Management API bills and checks quota against the project itself, not against
  # the project that owns the caller's OAuth client (gcloud's, for user credentials).
  user_project_override = true
  billing_project       = var.project_id

  default_labels = local.labels
}
