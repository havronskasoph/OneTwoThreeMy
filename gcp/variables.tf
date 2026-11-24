variable "project_id" {
  type        = string
  description = "Google Cloud project ID (permanent, globally unique), e.g. spry-havronska-2026."

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "6-30 characters: lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "region" {
  type        = string
  description = "Region for Cloud Run, Cloud SQL and Artifact Registry (us-central1 has the free tiers)."
  default     = "us-central1"
}

variable "project_name" {
  type        = string
  description = "Prefix for resource names, and the PROJECT_NAME label (same as on AWS)."
  default     = "meetings"
}

# --- Database (database.tf) ---

variable "db_tier" {
  type        = string
  description = "Cloud SQL machine type. db-f1-micro is the smallest shared-core tier (0.6 GB, $0.0105/h)."
  default     = "db-f1-micro"
}

variable "db_running" {
  type        = bool
  description = "false stops the Cloud SQL instance (activation policy NEVER): no compute billed, storage still is."
  default     = true
}

variable "db_deletion_protection" {
  type        = bool
  description = "Protect the instance from `terraform destroy`. Off for a lab that must be cleaned up."
  default     = false
}

# --- API (run.tf) ---

variable "backend_image" {
  type        = string
  description = <<-EOT
    Backend image for Cloud Run and the migration job. The first apply uses Google's sample image,
    because Artifact Registry is empty until `make gcp-push`; then set it to the pushed image
    (<region>-docker.pkg.dev/<project>/meetings/backend:<tag>).
  EOT
  default     = "us-docker.pkg.dev/cloudrun/container/hello"
}

variable "api_public" {
  type        = bool
  description = <<-EOT
    Let anyone on the internet call the API (roles/run.invoker for allUsers). Only safe because the
    API verifies Cognito ID tokens itself, so set cognito_user_pool_id. With an empty pool ID the API
    has no auth, and this must stay false.
  EOT
  default     = true
}

variable "cognito_region" {
  type        = string
  description = "Region of the Cognito user pool that still runs on AWS."
  default     = "us-east-1"
}

variable "cognito_user_pool_id" {
  type        = string
  description = "Cognito user pool whose ID tokens the API accepts (`make infra-outputs` on the AWS side)."
  default     = ""
}

variable "cognito_client_id" {
  type        = string
  description = "Cognito app client the ID tokens must be issued to."
  default     = ""
}

variable "extra_cors_origins" {
  type        = list(string)
  description = "Browser origins besides the Firebase Hosting site that may call the API directly (local development)."
  default     = ["http://localhost:3000", "http://localhost:5173"]
}
