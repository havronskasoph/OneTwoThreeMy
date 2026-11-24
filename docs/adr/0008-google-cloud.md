# ADR 0008: Run the core of the Meetings App on Google Cloud as a second environment

- Status: accepted
- Date: 2026-11-24

## Context

The app runs on AWS (Labs 4–7): the SPA on S3 + CloudFront, the FastAPI backend on Lambda behind a
function URL, Aurora Serverless v2 (0–1 ACU, pauses after 5 minutes), Cognito, the weekly report
(EventBridge Scheduler → SQS → Lambda → S3 → Lambda → SES) and the agenda parser (Claude on Bedrock).
Everything except the CloudFormation stacks is Terraform in HCP Terraform (ADR 0007).

Lab 9 asks what it would take to run the same system on Google Cloud, and what it would cost. The
core that makes the app usable (site, API, database) moves; sign-in, the report and the parser stay
on AWS for now. We have no Google Cloud billing account, so the deliverable is a Terraform
configuration that validates and an image that runs the way Cloud Run runs it, not a live deployment.

## Decision: a GCP service for every piece

| Piece on AWS | On Google Cloud | Decision | Why |
| --- | --- | --- | --- |
| S3 + CloudFront (Free plan) + WAF | **Firebase Hosting** | **Replace** | CDN, HTTPS and a managed certificate included; free plan 10 GB stored, 360 MB/day out. A bare Cloud Storage bucket has no HTTPS on a custom domain without a load balancer, which bills by the hour. Hosting also rewrites `/api/**` to Cloud Run, so the site and the API share one origin, as they could behind CloudFront. |
| Lambda + function URL, FastAPI + Mangum | **Cloud Run** | **Replace** | Runs our container, scales to zero, HTTPS URL included, no 15-minute limit. The Mangum adapter is now an optional `lambda` extra installed only by `Dockerfile.lambda`; `back/Dockerfile` serves uvicorn on `$PORT` and is the same image in Docker Compose and on Cloud Run. Request-based billing (`cpu_idle = true`), min instances 0. |
| `make aws-backend-migrate` (Lambda `migrate` action) | **Cloud Run job** `meetings-migrate` | **Replace** | Same image, command `alembic upgrade head && python -m app.seed`, run once per deploy (`make gcp-migrate`). Instances never migrate on start. |
| ECR | **Artifact Registry** | **Replace** | 0.5 GB free. A cleanup policy keeps the 3 newest images (~106 MB each). |
| Aurora Serverless v2, 0–1 ACU | **Cloud SQL for PostgreSQL 16, db-f1-micro, 10 GB SSD, zonal, no backups** | **Replace** | Same engine and version, so models, Alembic migrations and queries move unchanged. It does not pause: it bills until stopped (see Database below). |
| DynamoDB | Firestore | **Not used** | We never left SQL. Firestore is the option if the idle bill matters more than relations (below). |
| Cognito user pool + Google | Identity Platform | **Keep on AWS** | The Cloud Run API verifies the existing pool's ID tokens (`COGNITO_*` env vars; it downloads the JWKS, since Cloud Run has internet egress). Moving means the users' passwords cannot be exported: everyone would reset, or we would build lazy migration. Stretch goal. |
| EventBridge Scheduler | Cloud Scheduler | **Keep on AWS** (report stays) | 3 jobs free per billing account when it moves. |
| SQS | Pub/Sub or Cloud Tasks | **Keep on AWS** | Cloud Tasks is the closer fit for the report (one task per week, retries, a dead-letter path through a max-attempts setting). |
| S3 event → Lambda | Cloud Storage + Eventarc → Cloud Run | **Keep on AWS** | Moves with the report. |
| SES | no Google service | **Keep SES** | See E-mail below. |
| Bedrock (Claude Opus 5.5) | Vertex AI (Gemini; Claude through Model Garden) | **Keep on AWS** | The parser works and is paid on AWS; the free-trial credit does not cover partner models on Vertex. Comparing Gemini with Claude on our 10 test agendas is a stretch goal. |
| Secrets Manager (DB credentials) | **Secret Manager** | **Replace** | Terraform generates the password (`random_password`), stores it as a secret version, and Cloud Run reads it as `DB_PASSWORD`. Only `meetings-api` may read it, and only this secret. 6 active versions free. |
| CloudWatch Logs | **Cloud Logging** | **Replace** | Automatic for Cloud Run; 50 GiB/month free. |
| IAM roles | **Service accounts + IAM** | **Replace** | `meetings-api` (the API and the job: `cloudsql.client`, `secretAccessor` on one secret). `terraform-meetings` for HCP Terraform, `github-deploy` for CI, both reached through Workload Identity Federation (`gcp/bootstrap/`). No service account keys anywhere. |
| Terraform `aws` provider, workspace `meetings-dev` | **`google` / `google-beta` provider, workspace `meetings-gcp`** | **Replace** | A separate root module `gcp/` with its own state: one plan cannot break both clouds. APIs are enabled from Terraform, so a fresh project is reproducible. |

### Database

| Option | Latency | Monthly bill (us-central1) | Code |
| --- | --- | --- | --- |
| **Cloud SQL around the clock** (chosen) | In-region, through the connector's Unix socket: about a millisecond per query | $7.67 compute + $1.70 storage = **$9.37**, used or not | None. Same PostgreSQL 16, same Alembic migrations |
| Cloud SQL stopped at night / between demos | Same while running; starting a stopped instance takes minutes, not Aurora's ~15 s, so it must be started before use (by hand or a scheduled job) | Storage $1.70 **plus $0.01/h for its public IPv4 while it is stopped** ("IPv4 addresses while idle" on the Cloud SQL pricing page). Stopped all month: $1.70 + $7.30 = $9.00, barely less than running. Saves real money only with a private IP (VPC + private services access + Direct VPC egress from Cloud Run) | None; operations only |
| Firestore | Single-digit ms per document read; a page that reads many documents pays per document | **$0** at student traffic: 50,000 reads and 20,000 writes free every day | Rewrite: models, the meeting ↔ participant join, the ownership query and every migration become document access, with data duplicated per screen |
| Keep Aurora on AWS, call it across clouds | us-central1 ↔ us-east-1 is ~30 ms round trip per query; a list request makes several | Aurora as today, plus AWS egress ($0.09/GB) and a way into a private VPC: a public database endpoint (no) or a site-to-site VPN (AWS Site-to-Site VPN ~$0.05/h per connection plus Google HA VPN ~$0.05/h per tunnel, two tunnels: roughly $110/month before any traffic) | None in the app, but the network is the hardest part of the system |

**Chosen: Cloud SQL db-f1-micro, running while the lab is in use, destroyed afterwards** (a deleted
instance bills nothing; `terraform destroy` in `gcp/`). The ~$9/month is the price of keeping SQL
and our code unchanged. We keep the public IP with no authorized networks and connect through the
Cloud SQL connector, because a private IP needs a VPC, private services access and VPC egress for
Cloud Run, which is more infrastructure than a lab environment that is deleted after use deserves.
If the GCP environment ever stays up between uses, switch to a private IP first, then stop it at
night.

**Data:** the GCP database starts empty; the migration job runs Alembic against it and seeds the 5
sample participants. We did not `pg_dump` Aurora: Aurora remains the source of truth of the AWS
environment, and the weekly report on AWS keeps reading Aurora. The two environments do not share
data, which is why this is a second environment, not a migration.

### E-mail

The weekly report stays on AWS, so it keeps using SES. If it moves to Google Cloud, there are two
choices: keep SES and call it from Cloud Run (multicloud is allowed), with AWS credentials that come
from a web identity federation of the Cloud Run service account's Google ID token, so no AWS key is
stored; or a provider such as Mailgun or SendGrid, whose API key lives in Secret Manager as
`meetings-mail-api-key`, readable only by the report job's own service account (not `meetings-api`).
We would keep SES: the domain is verified there and its cost is $0.10 per 1,000 e-mails.

### What we would not move, and why

- **Sign-in (Cognito):** the user pool holds the accounts that signed up; passwords cannot be
  exported. Moving forces a reset or a lazy-migration Lambda trigger for little gain at our size
  (Cognito's 10,000 free MAU are plenty).
- **The agenda parser (Bedrock):** it is evaluated and budgeted on Bedrock (ADR 0006), and the
  trial credit does not pay for Claude on Vertex AI. Moving it only makes sense together with a
  model comparison.
- **The weekly report:** five AWS services wired together (Scheduler, SQS with a DLQ, two Lambdas,
  S3 events, SES). It reads Aurora, so it moves only if the database moves for real.

## Consequences

- The Cloud Run API needs `cognito_user_pool_id` set to be public: `api_public = true` has a
  precondition that refuses to grant `allUsers` the invoker role when the API would have no auth.
- The Firebase origins (`https://<project>.web.app`, `.firebaseapp.com`) must be added to
  `local_origins` in the `meetings-dev` workspace, so Cognito accepts them as callback URLs and the
  parser's function URL allows them in CORS.
- `terraform-meetings` needs three roles beyond the six in the lab, and we say so:
  `iam.serviceAccountAdmin` (to create `meetings-api`), `resourcemanager.projectIamAdmin` (Cloud SQL
  roles exist only at project level, so granting `cloudsql.client` is a project IAM change) and
  `firebase.admin` (to add Firebase to the project and create the Hosting site).
- db-f1-micro allows 25 connections, so Cloud Run is capped at one instance (SQLAlchemy pool 5 +
  overflow 10). Shared-core tiers are not covered by the Cloud SQL SLA.
- The Terraform state contains the database password (as on AWS, ADR 0007); the workspace is
  limited to the team.
- What moved without changes: the application code, the SQL schema and migrations, the SPA. What
  changed: the entry point (uvicorn instead of Mangum), migrations (a job instead of a Lambda
  action), and all the infrastructure code. The lock-in is in the managed services around compute
  (Cognito, SES, Bedrock, the report pipeline), not in compute or the database.
