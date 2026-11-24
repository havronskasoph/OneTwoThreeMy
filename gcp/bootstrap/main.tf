# Part 0, applied once from a laptop by a project owner (`gcloud auth application-default login`),
# with a local state that is not committed: the identities that later runs use, and no keys.
#
#   terraform -chdir=gcp/bootstrap init
#   terraform -chdir=gcp/bootstrap apply -var project_id=spry-havronska-2026
#
# - terraform-meetings: the service account HCP Terraform runs gcp/ as. Only the roles it needs on
#   this project, never Owner or Editor.
# - A workload identity pool with an OIDC provider for HCP Terraform (app.terraform.io): a run of the
#   workspace meetings-gcp presents a short-lived signed token, Google exchanges it for a short-lived
#   token of terraform-meetings. Nothing secret is stored in HCP Terraform.
# - The same for GitHub Actions (token.actions.githubusercontent.com), for the CI stretch goal: only
#   this repository's main branch, checked by numeric IDs (names can be re-registered by someone else),
#   may impersonate github-deploy, which can push images and deploy, but not change IAM.

terraform {
  required_version = ">= 1.10"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.0"
    }
  }
}

provider "google" {
  project = var.project_id
}

variable "project_id" {
  type        = string
  description = "Google Cloud project ID."
}

variable "hcp_organization" {
  type    = string
  default = "ooad-havronskasoph"
}

variable "hcp_workspace" {
  type    = string
  default = "meetings-gcp"
}

# `curl -s https://api.github.com/repos/havronskasoph/OneTwoThreeMy | jq '.id, .owner.id'`
variable "github_repository_id" {
  type    = string
  default = "1410434467"
}

variable "github_owner_id" {
  type    = string
  default = "245693313"
}

data "google_project" "this" {}

resource "google_project_service" "this" {
  for_each = toset([
    "cloudresourcemanager.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "serviceusage.googleapis.com",
    "sts.googleapis.com",
  ])

  service            = each.value
  disable_on_destroy = false
}

# --- The service account Terraform runs as ---

resource "google_service_account" "terraform" {
  account_id   = "terraform-meetings"
  display_name = "Terraform (HCP Terraform workspace meetings-gcp)"

  depends_on = [google_project_service.this]
}

locals {
  terraform_roles = [
    # The six roles from the lab:
    "roles/run.admin",
    "roles/cloudsql.admin",
    "roles/artifactregistry.admin",
    "roles/secretmanager.admin",
    "roles/serviceusage.serviceUsageAdmin",
    "roles/iam.serviceAccountUser", # deploy Cloud Run as meetings-api
    # Needed by gcp/ beyond that list (see ADR 0008):
    "roles/iam.serviceAccountAdmin",         # create the meetings-api service account
    "roles/resourcemanager.projectIamAdmin", # grant it roles/cloudsql.client (project-level only)
    "roles/firebase.admin",                  # add Firebase to the project, create the Hosting site
  ]
}

resource "google_project_iam_member" "terraform" {
  for_each = toset(local.terraform_roles)

  project = var.project_id
  role    = each.value
  member  = google_service_account.terraform.member
}

# --- HCP Terraform → Google, without keys ---

resource "google_iam_workload_identity_pool" "hcp" {
  workload_identity_pool_id = "hcp-terraform"
  display_name              = "HCP Terraform"

  depends_on = [google_project_service.this]
}

resource "google_iam_workload_identity_pool_provider" "hcp" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.hcp.workload_identity_pool_id
  workload_identity_pool_provider_id = "app-terraform-io"
  display_name                       = "app.terraform.io"

  oidc {
    issuer_uri = "https://app.terraform.io"
  }

  attribute_mapping = {
    "google.subject"                        = "assertion.sub"
    "attribute.terraform_organization_name" = "assertion.terraform_organization_name"
    "attribute.terraform_workspace_name"    = "assertion.terraform_workspace_name"
    "attribute.terraform_run_phase"         = "assertion.terraform_run_phase"
  }

  # Only runs of our workspace in our organization get a token at all.
  attribute_condition = "assertion.terraform_organization_name == \"${var.hcp_organization}\" && assertion.terraform_workspace_name == \"${var.hcp_workspace}\""
}

resource "google_service_account_iam_member" "hcp_impersonates_terraform" {
  service_account_id = google_service_account.terraform.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.hcp.name}/attribute.terraform_workspace_name/${var.hcp_workspace}"
}

# --- GitHub Actions → Google, without keys (CI stretch goal) ---

resource "google_service_account" "github_deploy" {
  account_id   = "github-deploy"
  display_name = "GitHub Actions deploy (image push, Cloud Run, Firebase Hosting)"

  depends_on = [google_project_service.this]
}

resource "google_project_iam_member" "github_deploy" {
  for_each = toset([
    "roles/artifactregistry.writer",
    "roles/run.developer",
    "roles/iam.serviceAccountUser",
    "roles/firebasehosting.admin",
  ])

  project = var.project_id
  role    = each.value
  member  = google_service_account.github_deploy.member
}

resource "google_iam_workload_identity_pool" "github" {
  workload_identity_pool_id = "github"
  display_name              = "GitHub Actions"

  depends_on = [google_project_service.this]
}

resource "google_iam_workload_identity_pool_provider" "github" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "github-actions"
  display_name                       = "token.actions.githubusercontent.com"

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }

  attribute_mapping = {
    "google.subject"                = "assertion.sub"
    "attribute.repository_id"       = "assertion.repository_id"
    "attribute.repository_owner_id" = "assertion.repository_owner_id"
    "attribute.ref"                 = "assertion.ref"
  }

  # Numeric IDs, not "owner/repo": a deleted account or repository name can be registered again
  # by someone else, the numeric ID cannot.
  attribute_condition = "assertion.repository_owner_id == \"${var.github_owner_id}\" && assertion.repository_id == \"${var.github_repository_id}\" && assertion.ref == \"refs/heads/main\""
}

resource "google_service_account_iam_member" "github_impersonates_deploy" {
  service_account_id = google_service_account.github_deploy.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.repository_id/${var.github_repository_id}"
}

# --- What to paste where ---

output "hcp_workspace_env" {
  description = "Environment variables for the HCP Terraform workspace meetings-gcp (dynamic provider credentials)."
  value = {
    TFC_GCP_PROVIDER_AUTH             = "true"
    TFC_GCP_RUN_SERVICE_ACCOUNT_EMAIL = google_service_account.terraform.email
    TFC_GCP_WORKLOAD_PROVIDER_NAME    = google_iam_workload_identity_pool_provider.hcp.name
  }
}

output "github_actions_auth" {
  description = "Inputs for google-github-actions/auth in a workflow (permissions: id-token: write)."
  value = {
    workload_identity_provider = google_iam_workload_identity_pool_provider.github.name
    service_account            = google_service_account.github_deploy.email
  }
}

output "project_number" {
  value = data.google_project.this.number
}
