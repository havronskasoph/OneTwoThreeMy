# Cloud SQL for PostgreSQL: the smallest shared-core tier, 10 GB SSD. Unlike Aurora Serverless v2 it
# does not pause when idle: it bills every hour it runs. `db_running = false` (or `make gcp-db-stop`)
# stops it; storage is still billed while stopped.

resource "google_sql_database_instance" "db" {
  name             = "${var.project_name}-pg"
  database_version = "POSTGRES_16"
  region           = var.region

  deletion_protection = var.db_deletion_protection

  settings {
    tier = var.db_tier
    # PostgreSQL 16 defaults to Enterprise Plus, which has no shared-core tiers.
    edition           = "ENTERPRISE"
    availability_type = "ZONAL"
    activation_policy = var.db_running ? "ALWAYS" : "NEVER"

    disk_type       = "PD_SSD"
    disk_size       = 10
    disk_autoresize = false

    # A lab database: no automated backups (they bill storage) and no point-in-time recovery.
    backup_configuration {
      enabled = false
    }

    # A public IP with no authorized networks: nothing can connect over it directly. Cloud Run
    # reaches the instance through the Cloud SQL connector (IAM-checked, encrypted), mounted as a
    # Unix socket, so there is no VPC connector and no private services access to pay for.
    ip_configuration {
      ipv4_enabled = true
      ssl_mode     = "ENCRYPTED_ONLY"
    }

    user_labels = local.labels
  }

  depends_on = [google_project_service.this]
}

resource "google_sql_database" "app" {
  name     = var.project_name
  instance = google_sql_database_instance.db.name
}

# The password is generated here and stored only in Secret Manager (and in the Terraform state, which
# lives in HCP Terraform with restricted access). It is never in the repository or in an image.
resource "random_password" "db" {
  length  = 32
  special = false
}

resource "google_sql_user" "app" {
  name     = var.project_name
  instance = google_sql_database_instance.db.name
  password = random_password.db.result
}

resource "google_secret_manager_secret" "db_password" {
  secret_id = "${var.project_name}-db-password"

  replication {
    auto {}
  }

  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "db_password" {
  secret      = google_secret_manager_secret.db_password.id
  secret_data = random_password.db.result
}
