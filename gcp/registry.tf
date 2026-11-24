# Artifact Registry: the backend image (0.5 GB free). Old images are deleted automatically, so the
# repository stays inside the free tier: one image of this backend is about 106 MB, so the
# three kept versions fit in it.
resource "google_artifact_registry_repository" "backend" {
  repository_id = var.project_name
  location      = var.region
  format        = "DOCKER"
  description   = "Meetings App backend images (Cloud Run)"

  cleanup_policy_dry_run = false

  cleanup_policies {
    id     = "keep-latest-3"
    action = "KEEP"
    most_recent_versions {
      keep_count = 3
    }
  }

  cleanup_policies {
    id     = "delete-older"
    action = "DELETE"
    condition {
      older_than = "604800s" # 7 days; KEEP above wins for the three newest
    }
  }

  depends_on = [google_project_service.this]
}
