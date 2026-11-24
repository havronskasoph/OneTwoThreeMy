# The API on Cloud Run: the same container image as in Docker Compose (back/Dockerfile), with no Lambda
# adapter. Cloud Run sends HTTP to $PORT, scales to zero, and gives the service an HTTPS URL.

# The identity the API runs as. Not the default compute service account, which starts with Editor.
resource "google_service_account" "api" {
  account_id   = "${var.project_name}-api"
  display_name = "Meetings API (Cloud Run)"

  depends_on = [google_project_service.this]
}

# Connect to Cloud SQL through the connector. Cloud SQL roles exist only at project level.
resource "google_project_iam_member" "api_cloudsql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = google_service_account.api.member
}

# Read this one secret, not every secret in the project.
resource "google_secret_manager_secret_iam_member" "api_db_password" {
  secret_id = google_secret_manager_secret.db_password.id
  role      = "roles/secretmanager.secretAccessor"
  member    = google_service_account.api.member
}

locals {
  hosting_origins = [
    "https://${var.project_id}.web.app",
    "https://${var.project_id}.firebaseapp.com",
  ]

  # Environment shared by the service and the migration job. The app reads DB_* parts (app/config.py);
  # a DB_HOST that starts with "/" makes psycopg use the Unix socket the connector mounts there.
  db_env = {
    DB_HOST = "/cloudsql/${google_sql_database_instance.db.connection_name}"
    DB_PORT = "5432"
    DB_USER = google_sql_user.app.name
    DB_NAME = google_sql_database.app.name
  }
  api_env = merge(local.db_env, {
    CORS_ORIGINS         = join(",", concat(local.hosting_origins, var.extra_cors_origins))
    COGNITO_REGION       = var.cognito_region
    COGNITO_USER_POOL_ID = var.cognito_user_pool_id
    COGNITO_CLIENT_ID    = var.cognito_client_id
  })
}

resource "google_cloud_run_v2_service" "api" {
  name                = "${var.project_name}-api"
  location            = var.region
  ingress             = "INGRESS_TRAFFIC_ALL"
  deletion_protection = false

  template {
    service_account = google_service_account.api.email

    scaling {
      min_instance_count = 0 # scale to zero: no requests, no bill
      # db-f1-micro allows 25 connections; one instance with SQLAlchemy's pool (5 + 10 overflow)
      # stays under it. Raise both together.
      max_instance_count = 1
    }
    max_instance_request_concurrency = 40
    timeout                          = "30s"

    volumes {
      name = "cloudsql"
      cloud_sql_instance {
        instances = [google_sql_database_instance.db.connection_name]
      }
    }

    containers {
      image = var.backend_image

      ports {
        container_port = 8080 # Cloud Run sets PORT=8080; the image listens on $PORT
      }

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
        cpu_idle          = true # request-based billing: CPU only while a request is handled
        startup_cpu_boost = true
      }

      dynamic "env" {
        for_each = local.api_env
        content {
          name  = env.key
          value = env.value
        }
      }

      env {
        name = "DB_PASSWORD"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.db_password.secret_id
            version = "latest"
          }
        }
      }

      volume_mounts {
        name       = "cloudsql"
        mount_path = "/cloudsql"
      }
    }
  }

  depends_on = [
    google_project_iam_member.api_cloudsql_client,
    google_secret_manager_secret_iam_member.api_db_password,
    google_secret_manager_secret_version.db_password,
  ]
}

# Unauthenticated invocations, because the API checks Cognito ID tokens itself (app/auth.py).
resource "google_cloud_run_v2_service_iam_member" "public" {
  count = var.api_public ? 1 : 0

  name     = google_cloud_run_v2_service.api.name
  location = google_cloud_run_v2_service.api.location
  role     = "roles/run.invoker"
  member   = "allUsers"

  lifecycle {
    precondition {
      condition     = var.cognito_user_pool_id != ""
      error_message = "api_public = true needs cognito_user_pool_id: without it the API has no auth at all."
    }
  }
}

# Migrations: the same image runs Alembic once per deploy (`make gcp-migrate`), instead of every
# instance migrating on start. The Lambda equivalent was `make aws-backend-migrate`.
resource "google_cloud_run_v2_job" "migrate" {
  name                = "${var.project_name}-migrate"
  location            = var.region
  deletion_protection = false

  template {
    task_count = 1

    template {
      service_account = google_service_account.api.email
      max_retries     = 0
      timeout         = "300s"

      volumes {
        name = "cloudsql"
        cloud_sql_instance {
          instances = [google_sql_database_instance.db.connection_name]
        }
      }

      containers {
        image   = var.backend_image
        command = ["sh", "-c", "alembic upgrade head && python -m app.seed"]

        dynamic "env" {
          for_each = merge(local.db_env, { SEED = "true" })
          content {
            name  = env.key
            value = env.value
          }
        }

        env {
          name = "DB_PASSWORD"
          value_source {
            secret_key_ref {
              secret  = google_secret_manager_secret.db_password.secret_id
              version = "latest"
            }
          }
        }

        volume_mounts {
          name       = "cloudsql"
          mount_path = "/cloudsql"
        }
      }
    }
  }

  depends_on = [
    google_project_iam_member.api_cloudsql_client,
    google_secret_manager_secret_iam_member.api_db_password,
    google_secret_manager_secret_version.db_password,
  ]
}
