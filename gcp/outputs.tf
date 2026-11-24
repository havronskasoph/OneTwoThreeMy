output "api_url" {
  description = "Cloud Run URL of the API (https://…run.app)."
  value       = google_cloud_run_v2_service.api.uri
}

output "site_url" {
  description = "Firebase Hosting URL of the frontend."
  value       = google_firebase_hosting_site.default.default_url
}

output "image_repository" {
  description = "Where `make gcp-push` pushes the backend image."
  value       = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.backend.repository_id}/backend"
}

output "db_connection_name" {
  description = "Cloud SQL instance connection name (project:region:instance)."
  value       = google_sql_database_instance.db.connection_name
}

output "db_instance" {
  description = "Cloud SQL instance name, for `gcloud sql instances patch … --activation-policy`."
  value       = google_sql_database_instance.db.name
}

output "migrate_job" {
  description = "Cloud Run job that runs Alembic migrations (`make gcp-migrate`)."
  value       = google_cloud_run_v2_job.migrate.name
}

output "api_service_account" {
  description = "The identity the API runs as."
  value       = google_service_account.api.email
}
