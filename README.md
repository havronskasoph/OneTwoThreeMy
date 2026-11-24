# Meetings App

Monorepo with a FastAPI backend (`back/`), a React + shadcn/ui frontend (`front/`) and PostgreSQL,
all started with Docker Compose. See meetings in a week or day calendar, add them (title, time,
description, participants, call link, place), edit and remove them.

## Run everything

```bash
make up          # = cp .env.example .env (first time) + docker compose up --build --wait, then
                 #   docker compose watch: rebuilds backend/frontend when their files change
make start       # the same without watching (returns once the stack is healthy)
make help        # all targets: logs, test, lint, format, clean, aws-*
```

- App: http://localhost:3000 (the calendar; `/login/` starts sign-in). Until Cognito is set up (see
  [Sign-in](#sign-in-cognito)), nothing is checked: everyone is one local user (`dev@localhost`).
- API docs: http://localhost:3000/api/docs (or http://localhost:8000/api/docs directly)

If a host port is already taken, change `DB_PORT`, `BACKEND_PORT` or `FRONTEND_PORT` in `.env`.
`SEED=true` inserts 5 sample participants on first start. `docker compose down -v` wipes the database.

## Layout

```
compose.yaml      # db, backend, frontend
back/             # FastAPI + SQLAlchemy 2 + Alembic
  app/
    main.py       # app, CORS, error handlers
    lambda_handler.py # AWS Lambda entry point (Mangum, the optional `lambda` extra) + migrate action
    models.py     # User, Meeting (owner_id → users), Participant, meeting_participants
    auth.py       # Cognito ID-token verification, current user
    schemas.py    # Pydantic request/response models
    services/     # business logic
    routers/      # /api/meetings, /api/participants, /api/health
    reports/      # weekly meetings report (CSV) and its builder Lambda handler
    ai/           # Paste an agenda: Claude-on-Bedrock parser and its Lambda handler
  alembic/        # migrations (run on container start; on AWS via `make aws-backend-migrate`)
  Dockerfile        # Docker Compose and Google Cloud Run image: uvicorn on $PORT, no Lambda adapter
  Dockerfile.lambda # AWS Lambda image
  tests/
front/            # Vite + React + TypeScript + Tailwind + shadcn/ui
  src/
    pages/        # HomePage (/, the calendar once signed in), LoginPage (/login/, redirects to
                  # Cognito's managed login), AuthCallbackPage (/auth/callback, back from Cognito)
    components/   # MeetingsCalendar, MeetingFormDialog, AgendaDialog, DeleteMeetingDialog, ParticipantsMultiSelect
    components/ui # generated shadcn components
    hooks/        # TanStack Query hooks
    lib/calendar.ts # date helpers and the overlap layout for the calendar
    lib/auth.ts   # react-oidc-context settings for Cognito, session hook, ID token, sign-out URL
    lib/api.ts    # typed fetch wrapper (VITE_API_URL = backend origin, empty = same origin)
    lib/parser.ts # agenda parser client (VITE_PARSER_URL; empty = Paste an agenda hidden)
  nginx.conf      # serves the SPA, proxies /api to backend
infra/            # Terraform (*.tf): auth, reports, ai; CloudFormation (*.yaml): backend-ecr, backend, frontend
gcp/              # Terraform for Google Cloud (Lab 9): Cloud Run, Cloud SQL, Artifact Registry, Firebase Hosting
```

## API

| Method | Path | Description |
| --- | --- | --- |
| GET | `/api/health` | Liveness + DB check (no sign-in needed) |
| GET | `/api/me` | The signed-in user (created on first request) |
| PATCH | `/api/me` | Update the user's `name` |
| GET | `/api/meetings` | List meetings with participants, by start time |
| GET | `/api/meetings/{id}` | One meeting |
| POST | `/api/meetings` | Create a meeting |
| PUT | `/api/meetings/{id}` | Replace a meeting (same body as POST) |
| DELETE | `/api/meetings/{id}` | Delete a meeting |
| PUT | `/api/meetings/{id}/agenda` | Save the agenda (`items`, `action_items`), optionally with the `ai_suggestion` it started from |
| GET | `/api/participants?q=` | List/search participants |
| POST | `/api/participants` | Create a participant (409 on duplicate email) |
| DELETE | `/api/participants/{id}` | Delete a participant |

Everything except `/api/health` needs `Authorization: Bearer <Cognito ID token>`. Meetings are
personal: each belongs to the user who created it (`owner_id`), and other users get 404 for it. The
participant directory is shared. All IDs are UUIDs. A meeting needs a title, `starts_at` and `ends_at` (ISO 8601 with a timezone, end after start)
and at least one of `call_link` or `place`.

## Sign-in (Cognito)

Sign-in uses Cognito's **managed login** (Essentials tier, `ManagedLoginVersion: 2`): one page with
sign-up and sign-in by email and password (sign-up sends a code to confirm the email) and **Continue
with Google**. The frontend never builds those forms: `/login/` calls `signinRedirect()` from
[react-oidc-context](https://github.com/authts/react-oidc-context) (authorization code flow with
PKCE, public client without a secret), and Cognito sends the browser back to `/auth/callback` with a
code that the library exchanges for tokens. The header then shows the user's email and **Sign out**,
which clears the local session and calls Cognito's `/logout`. The API verifies the ID token's
signature, issuer, audience and expiry against the pool's public keys and stores the user in the
`users` table (keyed by the token's `sub`).

Google is required. Once, in the Google Cloud console:

1. Google Auth Platform → Branding and Audience: user type **External**, scopes `openid`, `email`,
   `profile` only, then **Publish app** (status *In production*; in *Testing* only listed test users
   can sign in).
2. Clients → Create client → **Web application**, with the origin and redirect URI that
   `make aws-cognito-google` prints (they point to Cognito's domain, not to the site).
3. Put the client ID in `infra/terraform.tfvars` (`google_client_id`) and the secret in the HCP
   Terraform workspace as the sensitive variable `google_client_secret` (never in a file, never in
   the frontend). For local tools keep both in `.env` as `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET`.

```bash
# user pool, app client, Google provider, domain, managed login style: infra/auth.tf, applied by HCP Terraform
make aws-frontend-deploy  # rebuild the site with the pool's IDs
```

Then open `<site>/login/`. For local use, paste the `COGNITO_*` lines that `make aws-cognito-env`
prints into `.env` and run `make up`. With `COGNITO_USER_POOL_ID` empty, auth is off: no token is
checked and every request acts as one local user (`dev@localhost`).

On AWS the Lambda has no internet access, so `aws-backend-stack` downloads the pool's JWKS and passes
it in as `COGNITO_JWKS`. Cognito does not rotate user pool signing keys. Meetings created before
accounts existed have no owner, so nobody sees them.

## Local development

Backend (needs a Postgres, e.g. `docker compose up -d db`):

```bash
cd back
uv sync
DATABASE_URL=postgresql+psycopg://meetings:meetings@localhost:5432/meetings uv run alembic upgrade head
DATABASE_URL=postgresql+psycopg://meetings:meetings@localhost:5432/meetings uv run uvicorn app.main:app --reload
```

Frontend (Vite proxies `/api` to `http://localhost:8000`, override with `VITE_API_PROXY`):

```bash
cd front
npm install
npm run dev        # http://localhost:5173
```

## Tests

```bash
# backend: uses a separate database (created once)
docker compose exec db psql -U meetings -c "CREATE DATABASE meetings_test"
cd back && TEST_DATABASE_URL=postgresql+psycopg://meetings:meetings@localhost:5432/meetings_test uv run pytest

# frontend
cd front && npm test
```

## Code style

CI (`.github/workflows/code-style.yml`) runs on every push to `main` and on pull requests:

| Part | Tools | Run locally | Auto-fix |
| --- | --- | --- | --- |
| `back/` | Ruff (lint + format) | `uv run ruff check . && uv run ruff format --check .` | `uv run ruff check --fix . && uv run ruff format .` |
| `front/` | ESLint, Prettier, `tsc` | `npm run lint && npm run format:check && npm run typecheck` | `npm run format` |

Config lives in `back/pyproject.toml` (`[tool.ruff]`), `front/eslint.config.js` and `front/.prettierrc.json`.

## Deploy to Google Cloud (core only: site, API, database)

A second environment on Google Cloud, described in `gcp/` with its own state in the HCP Terraform
workspace `meetings-gcp`: the SPA on **Firebase Hosting** (which rewrites `/api/**` to the API), the
API on **Cloud Run** (the same `back/Dockerfile` image as Docker Compose, scaled to zero), **Cloud SQL
for PostgreSQL** db-f1-micro, the password in **Secret Manager**, the image in **Artifact Registry**.
Sign-in (Cognito), the agenda parser (Bedrock) and the weekly report (which reads Aurora) **still run
on AWS**. No service account keys: HCP Terraform and GitHub Actions use Workload Identity Federation
(`gcp/bootstrap/`), laptops use `gcloud auth application-default login`.

```bash
make gcp-init gcp-plan    # infrastructure (apply in HCP Terraform)
make gcp-push             # image → Artifact Registry; set backend_image, apply again
make gcp-migrate          # Alembic on Cloud SQL (a Cloud Run job)
make gcp-frontend         # build + firebase deploy
make gcp-db-stop          # stop the database (storage and its idle public IP are still billed)
terraform -chdir=gcp destroy   # delete everything; the only way to $0
make gcp-local            # without an account: the Cloud Run image on PORT=8080 + PostgreSQL, site on :5000
```

Cloud SQL does not pause like Aurora: it bills about $9.40/month while it exists. Full steps:
[docs/gcp.md](docs/gcp.md); choices: [ADR 0008](docs/adr/0008-google-cloud.md); costs on both clouds:
[lab9/README.md](lab9/README.md).

## Deploy to AWS (backend on Lambda + Aurora Serverless, frontend on CloudFront)

Everything is deployed to **us-east-1**. CloudFront accepts custom-domain certificates only from that region. Infrastructure is code in `infra/`, in two tools.

**Terraform** (`infra/*.tf`, one root module, state and runs in the HCP Terraform workspace `meetings-dev`; see [ADR 0007](docs/adr/0007-terraform.md) and [docs/terraform.md](docs/terraform.md)):

- `infra/auth.tf`: Cognito user pool (Essentials; email + password with self sign-up and email code), Google identity provider, public app client (code flow + PKCE), prefix domain with managed login v2 and its default branding.
- `infra/reports.tf`: the weekly meetings report. EventBridge Scheduler → SQS (with a DLQ) → builder Lambda (backend image, in the VPC) → S3 via a gateway endpoint → mailer Lambda ([infra/lambda/report_mailer/](infra/lambda/report_mailer/index.py)) → SES. `make report-now WEEK=2026-W40`; see [docs/weekly-report.md](docs/weekly-report.md).
- `infra/ai.tf`: Paste an agenda. The agenda-parser Lambda (backend image, outside the VPC) behind a Cognito-authenticated function URL calls Claude on Amazon Bedrock and returns a suggested agenda; saving goes through the API. Plus a $5/month AWS Budgets alarm. `make llm-hello`, `make parse TEXT="…"`, `make ai-logs`; see [docs/ai-agenda.md](docs/ai-agenda.md) and [ADR 0006](docs/adr/0006-llm-agenda-parsing.md).
- `infra/main.tf` reads the CloudFormation stacks' outputs (VPC, database, image, site origins); `variables.tf`, `outputs.tf`, `terraform.tfvars` (non-secret values only; the repository is public).
- `infra/bootstrap/`: the IAM OIDC provider and role that HCP Terraform runs assume (applied once from a laptop).

Changes reach AWS only through HCP Terraform: a pull request that touches `infra/` gets a plan as a check, and a merge to `main` applies it. The Makefile never applies: `make infra-init` (once, after `terraform login`), `make infra-plan` (a speculative plan with your local files), `make infra-outputs`, `make infra-fmt`, `make infra-validate`.

**CloudFormation** (unchanged, deployed by the Makefile):

- `infra/backend-ecr.yaml`: ECR repository for the backend's Lambda container image (`back/Dockerfile.lambda`).
- `infra/backend.yaml`: VPC with private subnets, Aurora Serverless v2 PostgreSQL (scales to 0 ACU when idle), and a Lambda function with a public **function URL**, which is the backend URL.
- `infra/frontend.yaml`: private S3 bucket and CloudFront distribution for the SPA on the **flat-rate Free plan** ($0/month, with the WAF web ACL the plan requires), with an optional custom domain.

Every resource carries the tag `PROJECT_NAME=<project>`. It is set by the AWS provider's `default_tags` in Terraform, in the CloudFormation templates and as a stack tag, and `cert.sh` puts it on the ACM certificate. Some resource types can't be tagged in AWS at all: function URLs, Lambda permissions, the bucket policy, the CloudFront origin access control, Route 53 records and the pricing plan subscription.

```mermaid
flowchart LR
    B[Browser] -->|HTTPS| CF[CloudFront + WAF<br/>Free plan, optional custom domain]
    CF --> S3[(S3<br/>built SPA)]
    B -->|HTTPS, CORS| URL[Lambda function URL]
    URL --> L[Lambda<br/>FastAPI via Mangum<br/>private subnets]
    L -->|:5432| DB[(Aurora Serverless v2<br/>PostgreSQL, private subnets)]
    L -. image .-> ECR[ECR]
    B -->|"HTTPS, CORS: parse pasted text"| PURL[Parser function URL]
    PURL --> PL[Agenda parser Lambda<br/>outside the VPC]
    PL -->|Messages API| BR[Amazon Bedrock<br/>Claude]
    GH[GitHub<br/>pull request, merge] -->|VCS trigger| HCP[HCP Terraform<br/>plan, apply, state]
    HCP -->|"OIDC, short-lived role: Cognito, reports, parser"| API[AWS APIs]
    PL -. image .-> ECR
```

1. Put credentials into `.env` (an IAM user or role allowed to use CloudFormation, EC2/VPC, Lambda, ECR, RDS, Secrets Manager, S3, CloudFront, WAF, Pricing Plan Manager, ACM, Route 53, IAM and CloudWatch Logs):

   ```
   AWS_ACCESS_KEY_ID=...
   AWS_SECRET_ACCESS_KEY=...
   ```

2. Optionally copy `infra/backend.params.example.env` to `infra/backend.params.env` to override stack parameters (memory, Aurora capacity, seeding, …).
3. Deploy. The first run takes about 15 minutes, mostly waiting for Aurora and CloudFront:

   ```bash
   make aws-deploy   # = aws-backend-deploy, then aws-frontend-deploy
   ```

   The steps run in this order:

   1. **Terraform** (HCP Terraform, workspace `meetings-dev`): Cognito, the weekly report and the agenda parser. Redirect URLs and CORS cover localhost and the site's origins. A first-time setup also needs `infra/bootstrap/` (see [docs/terraform.md](docs/terraform.md)); `make aws-cognito-env` prints the `.env` lines for local use.
   2. **Backend** (`make aws-backend-deploy`): ECR stack → build and push the Lambda image → backend stack → `aws-backend-migrate` invokes the function with `{"action": "migrate"}` to run Alembic and seeding. It prints the function URL (`https://<id>.lambda-url.us-east-1.on.aws/`).
   3. **Frontend** (`make aws-frontend-deploy`): frontend stack → `npm run build` with `VITE_API_URL=<function URL>` and the `VITE_COGNITO_*` IDs → upload to S3 and invalidate CloudFront → allow the site's origin in the backend's `CORS_ORIGINS` and as a Cognito redirect URL. It prints the site URL.

Other targets: `make aws-backend-outputs`, `aws-backend-status`, `aws-backend-logs`, `aws-backend-health`, `aws-backend-migrate`, `aws-frontend-outputs`, `aws-frontend-publish` (rebuild and upload the frontend only), `aws-destroy`. Use `ARCH=amd64` to build an x86 Lambda instead of Graviton (`arm64`, the default). Use `CLOUDFRONT_PLAN=PAY_AS_YOU_GO` if the account can't subscribe to the Free plan (accounts on the AWS Free Tier are not eligible, and each account gets at most 3 free plans).

### Custom domain for the frontend (optional)

By default the site is served on its `*.cloudfront.net` domain. To add a custom domain (default `onetwothree.dobosevych.com`, override with `FRONTEND_DOMAIN=app.example.com`), deploy once and then run:

```bash
make aws-frontend-cert        # 1. request the ACM certificate (free, us-east-1) and set up DNS validation
make aws-frontend-https       # 2. wait until it is issued, attach it to CloudFront, allow it in CORS, set up DNS
make aws-frontend-https-check # 3. curl https://onetwothree.dobosevych.com/
```

- **Domain's zone in Route 53 (same account):** the zone is found automatically. The validation record and alias `A`/`AAAA` records to CloudFront are created for you.
- **Any other DNS provider:** step 1 prints a validation `CNAME` to add there. Step 2 prints the `CNAME <domain> → <id>.cloudfront.net` record to add.

`make aws-frontend-cert-status` and `make aws-frontend-dns` show the records again. Once the certificate is issued, every later `make aws-deploy` keeps the domain. The backend stays on its function URL.

**Cost.** There is no load balancer, NAT gateway or public IPv4 address. Lambda and function URLs fit in the always-free tier for a small app. CloudFront runs on the flat-rate Free plan, which costs $0 with no overage charges and also covers its WAF web ACL (a per-IP rate limit). Requests that WAF blocks don't count toward the plan's allowance. Aurora Serverless v2 has no free tier. With `DbMinCapacity=0` it pauses after 5 idle minutes, and then you pay only for storage (about $0.10/GB-month). While active it costs about $0.12 per ACU-hour. The first request after a pause waits about 15 seconds while Aurora resumes. The DB credentials secret costs $0.40/month. Run `make aws-destroy` when you are done. It keeps a final Aurora snapshot.

On AWS the backend reads `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER` and `DB_PASSWORD` instead of `DATABASE_URL`. The password is generated in Secrets Manager and resolved into the function's environment at deploy time, so the VPC needs no internet access. `DB_NULL_POOL=true` closes connections after each request, because idle connections from warm Lambdas would stop Aurora from pausing. Migrations do not run on cold start. `make aws-backend-migrate` runs them, and every `aws-backend-deploy` calls it.
