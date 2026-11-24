# The Meetings App core on Google Cloud (Lab 9)

The site, the API and the database also run on Google Cloud, as a second environment described by
[`gcp/`](../gcp/). Why each service was chosen: [ADR 0008](adr/0008-google-cloud.md). What it costs:
[lab9/README.md](../lab9/README.md#part-3).

```
browser ──HTTPS──> Firebase Hosting ── /api/** rewrite ──> Cloud Run: meetings-api ──Unix socket──> Cloud SQL
   │                (static SPA, CDN)                     (back/Dockerfile, $PORT,   (connector)    PostgreSQL 16
   │                                                       runs as meetings-api SA)                 db-f1-micro
   │                                                              │
   │                                                              └── DB_PASSWORD from Secret Manager
   └──> still on AWS: Cognito managed login, the agenda parser (Bedrock); the weekly report reads Aurora
```

| File | What |
| --- | --- |
| [gcp/versions.tf](../gcp/versions.tf) | HCP Terraform workspace `meetings-gcp`, `google` + `google-beta` providers |
| [gcp/main.tf](../gcp/main.tf) | Enables the APIs the project uses |
| [gcp/database.tf](../gcp/database.tf) | Cloud SQL instance, database, user; password generated into Secret Manager |
| [gcp/run.tf](../gcp/run.tf) | `meetings-api` service account, Cloud Run service, public invoker, migration job |
| [gcp/registry.tf](../gcp/registry.tf) | Artifact Registry with a cleanup policy |
| [gcp/hosting.tf](../gcp/hosting.tf) | Firebase project and Hosting site |
| [gcp/bootstrap/](../gcp/bootstrap/main.tf) | Once, from a laptop: `terraform-meetings` SA, Workload Identity Federation for HCP Terraform and GitHub Actions |
| [front/firebase.json](../front/firebase.json) | Hosting config: `dist/`, `/api/**` → Cloud Run, SPA fallback |

## Deploy

Prerequisites: a Google Cloud project with billing (Free Trial is enough), a budget alert
(Billing → Budgets & alerts, e.g. $5/month), the `gcloud` CLI, and `terraform login` done once.

```bash
export GCP_PROJECT=spry-havronska-2026
gcloud auth login && gcloud auth application-default login   # short-lived user credentials, no key file
gcloud config set project $GCP_PROJECT

# 1. Once: identities for Terraform and CI (local state, not committed)
terraform -chdir=gcp/bootstrap init
terraform -chdir=gcp/bootstrap apply -var project_id=$GCP_PROJECT
terraform -chdir=gcp/bootstrap output hcp_workspace_env
#    → put these three as environment variables in the HCP Terraform workspace meetings-gcp, and
#      project_id, cognito_user_pool_id, cognito_client_id as Terraform variables (none are secret).

# 2. Infrastructure. The first apply uses Google's sample image, because the registry is empty.
make gcp-init
make gcp-plan             # then apply the run in HCP Terraform (or `terraform -chdir=gcp apply`)

# 3. The real image, then point Cloud Run and the job at it
make gcp-push             # prints the image URI → set backend_image in the workspace, apply again
make gcp-migrate          # Alembic on the empty Cloud SQL database + 5 sample participants

# 4. The site
#    Add https://$GCP_PROJECT.web.app and https://$GCP_PROJECT.firebaseapp.com to local_origins in the
#    meetings-dev workspace (Cognito callbacks, parser CORS) and apply infra/ first.
make gcp-frontend
make gcp-health           # {"status":"ok"} through Firebase Hosting → Cloud Run → Cloud SQL
```

Open the `site_url` (`make gcp-outputs`) in a private window, sign in, and open the calendar: the
meetings come from Cloud SQL through `/api/meetings`.

## What still runs on AWS

Cognito (sign-in for both environments), the agenda parser (Claude on Bedrock), and the weekly
report, which reads Aurora, not Cloud SQL. The two environments have separate data.

## Stop and clean up

```bash
make gcp-db-stop          # stops compute billing; storage ($1.70/month) and the idle public IPv4
                          # ($0.01/h ≈ $7.30/month) are still billed. Set db_running = false in gcp/
                          # too, or the next apply starts it again.
make gcp-db-start

terraform -chdir=gcp destroy   # (or a destroy run in HCP Terraform) deletes everything: $0 afterwards
```

A stopped instance still costs about $9/month with its public IP, almost as much as a running one, so
**delete, don't stop**, when the environment is not needed for more than a few days. Check Billing →
Reports a day later.

## Without a Google Cloud account

`make gcp-local` runs the same image the way Cloud Run would (`docker run -e PORT=8080 -p 8080:8080`)
next to a PostgreSQL container, runs the migration job's command against the empty database, and
serves the built SPA on http://localhost:5000. `make gcp-local-down` removes it. `make gcp-validate`
checks both Terraform configurations without Google credentials.
