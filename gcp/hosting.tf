# Firebase Hosting for the static frontend: CDN, HTTPS and a managed certificate included, free plan
# 10 GB stored and 360 MB/day out. Terraform creates the site; `make gcp-frontend` builds the SPA and
# deploys it with the Firebase CLI (front/firebase.json), which also rewrites /api/** to the Cloud Run
# service: one origin, no CORS, like CloudFront in front of the function URL.

resource "google_firebase_project" "this" {
  provider = google-beta
  project  = var.project_id

  depends_on = [google_project_service.this]
}

resource "google_firebase_hosting_site" "default" {
  provider = google-beta
  project  = google_firebase_project.this.project
  site_id  = var.project_id # the default site: https://<project-id>.web.app
}
