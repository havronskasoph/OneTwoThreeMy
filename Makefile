# Meetings App — local Docker Compose workflow and AWS deployment (CloudFormation).
# Run `make` or `make help` to list targets.

SHELL := /bin/bash
.DEFAULT_GOAL := help

# .env holds compose settings and AWS credentials (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY,
# optionally AWS_SESSION_TOKEN). Only the keys defined in .env are exported.
-include .env
export $(shell sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' .env 2>/dev/null)

# ---------------------------------------------------------------------------
# Settings (override on the command line, e.g. `make aws-deploy ARCH=amd64`)
# ---------------------------------------------------------------------------
PROJECT     ?= meetings
# Everything is deployed to us-east-1: CloudFront takes custom-domain certificates only from there.
# (Set here, not in .env; `make … AWS_REGION=…` still overrides it for the backend.)
AWS_REGION  := us-east-1
export AWS_REGION
export AWS_DEFAULT_REGION := $(AWS_REGION)
# Print AWS CLI output directly instead of opening it in a pager (less).
export AWS_PAGER :=

# arm64 (Graviton, cheaper; native on Apple Silicon) or amd64
ARCH        ?= arm64
# Lambda only picks up a new image when its URI changes, so uncommitted builds get a unique tag.
ifndef TAG
TAG         := $(shell git describe --always --dirty=-dirty-$$(date +%Y%m%d%H%M%S) 2>/dev/null || date +%Y%m%d%H%M%S)
endif

BACKEND_ECR_STACK := $(PROJECT)-backend-ecr
BACKEND_STACK     := $(PROJECT)-backend
BACKEND_FUNCTION  := $(PROJECT)-backend
BACKEND_PARAMS    := infra/backend.params.env
FRONTEND_STACK    := $(PROJECT)-frontend
# Cognito, the weekly report and the agenda parser are Terraform in infra/*.tf, with state and runs
# in HCP Terraform (organization and workspace in infra/versions.tf).
TF                ?= terraform
# Every resource gets this tag (in the templates and as a stack tag).
STACK_TAGS        := PROJECT_NAME=$(PROJECT)

# CloudFront flat-rate Free plan ($0/month); PAY_AS_YOU_GO if the account can't subscribe (AWS Free Tier
# accounts, or 3 free plans already in use).
CLOUDFRONT_PLAN   ?= FREE

# Optional custom domain for the frontend (`make aws-frontend-https`, or set it in .env); empty =
# CloudFront domain only.
FRONTEND_DOMAIN   ?=
CERT_SH           := PROJECT_NAME=$(PROJECT) infra/scripts/cert.sh
# Browser origins the API always allows besides the frontend's (local development).
CORS_LOCAL        ?= http://localhost:3000,http://localhost:5173

LAMBDA_ARCH  = $(if $(filter arm64,$(ARCH)),arm64,x86_64)
HASH        := \#
COMMA       := ,
# $(shell) does not inherit exported variables in GNU make < 4.4 (macOS ships 3.81),
# so AWS lookups inside $(shell) load .env themselves.
LOAD_ENV    := set -a; [ -f .env ] && . ./.env; set +a; export AWS_REGION=$(AWS_REGION) AWS_DEFAULT_REGION=$(AWS_REGION);
AWS_SHELL   := $(LOAD_ENV) aws
# Recursive (=) so they are looked up only when a recipe needs them, after the stacks exist.
stack_output = $(shell $(AWS_SHELL) cloudformation describe-stacks --stack-name $(1) \
                 --query "Stacks[0].Outputs[?OutputKey=='$(2)'].OutputValue" --output text 2>/dev/null)
ECR_URI      = $(call stack_output,$(BACKEND_ECR_STACK),RepositoryUri)
ECR_REGISTRY = $(firstword $(subst /, ,$(ECR_URI)))
BACKEND_PARAMS_ARGS = $(shell [ -f $(BACKEND_PARAMS) ] && grep -v -e '^[[:space:]]*$(HASH)' -e '^[[:space:]]*$$' $(BACKEND_PARAMS))
backend_output  = $(call stack_output,$(BACKEND_STACK),$(1))
frontend_output = $(call stack_output,$(FRONTEND_STACK),$(1))
# An output of the Terraform configuration (read from the state in HCP Terraform; needs `make infra-init`).
tf_output       = $(shell $(LOAD_ENV) $(TF) -chdir=infra output -raw $(1) 2>/dev/null)
API_URL          = $(call backend_output,ApiUrl)
FRONTEND_ORIGINS = $(call frontend_output,SiteOrigins)
CORS_ORIGINS_AWS = $(CORS_LOCAL)$(if $(FRONTEND_ORIGINS),$(COMMA)$(FRONTEND_ORIGINS))
COGNITO_POOL_ID   = $(call tf_output,user_pool_id)
COGNITO_CLIENT    = $(call tf_output,user_pool_client_id)
FRONTEND_CERT_ARN = $(if $(FRONTEND_DOMAIN),$(shell $(LOAD_ENV) $(CERT_SH) arn $(FRONTEND_DOMAIN) 2>/dev/null))
FRONTEND_ZONE_ID  = $(shell $(LOAD_ENV) $(CERT_SH) zone-id $(FRONTEND_DOMAIN) 2>/dev/null)
# The custom domain is attached once its certificate is issued; until then only the CloudFront domain serves.
FRONTEND_DOMAIN_ARGS = $(if $(FRONTEND_CERT_ARN),CertificateArn=$(FRONTEND_CERT_ARN) DomainName=$(FRONTEND_DOMAIN) HostedZoneId=$(FRONTEND_ZONE_ID))

# A stack whose first create failed is left in ROLLBACK_COMPLETE (holding no resources) and can't be
# updated; delete it so the next deploy creates it again.
define clear_failed_stack
	@if [ "$$(aws cloudformation describe-stacks --stack-name $(1) --query 'Stacks[0].StackStatus' --output text 2>/dev/null)" = ROLLBACK_COMPLETE ]; then \
	  echo "Stack $(1) is in ROLLBACK_COMPLETE after a failed create; deleting it before deploying again"; \
	  aws cloudformation delete-stack --stack-name $(1) && aws cloudformation wait stack-delete-complete --stack-name $(1); \
	fi
endef

TEST_DB_URL := postgresql+psycopg://$(POSTGRES_USER):$(POSTGRES_PASSWORD)@localhost:$(or $(DB_PORT),5432)/meetings_test

##@ Local (Docker Compose)

.env:
	cp .env.example .env
	@echo "Created .env from .env.example — review it (ports, AWS credentials)."

.PHONY: up
up: start ## Start the stack, then rebuild backend/frontend whenever their files change (Ctrl+C stops watching)
	@echo "Watching back/ and front/ for changes — Ctrl+C stops watching, containers keep running."
	docker compose watch --no-up

.PHONY: start
start: .env ## Build and start db, backend and frontend in the background, without watching
	docker compose up -d --build --wait
	@echo "App: http://localhost:$(or $(FRONTEND_PORT),3000)   API docs: http://localhost:$(or $(FRONTEND_PORT),3000)/api/docs"

.PHONY: down
down: ## Stop all containers (data is kept)
	docker compose down

.PHONY: clean
clean: ## Stop containers and delete the database volume
	docker compose down -v --remove-orphans

.PHONY: restart
restart: down start ## Restart the stack

.PHONY: logs
logs: ## Follow logs of all services (SERVICE=backend to narrow)
	docker compose logs -f $(SERVICE)

.PHONY: ps
ps: ## Show container status
	docker compose ps

##@ Quality

.PHONY: test
test: test-back test-front ## Run all tests

.PHONY: test-back
test-back: .env ## Backend tests (starts the db container, creates meetings_test)
	docker compose up -d --wait db
	docker compose exec -T db psql -U $(POSTGRES_USER) -d $(POSTGRES_DB) -tAc \
	  "SELECT 1 FROM pg_database WHERE datname = 'meetings_test'" | grep -q 1 || \
	  docker compose exec -T db psql -U $(POSTGRES_USER) -d $(POSTGRES_DB) -c "CREATE DATABASE meetings_test"
	cd back && TEST_DATABASE_URL=$(TEST_DB_URL) uv run pytest -q

.PHONY: test-front
test-front: ## Frontend tests
	cd front && npm test

.PHONY: lint
lint: ## Code style checks (same as CI)
	cd back && uv run ruff check . && uv run ruff format --check .
	cd front && npm run lint && npm run format:check && npm run typecheck
	uvx cfn-lint infra/*.yaml
	$(TF) -chdir=infra fmt -check -recursive
	$(TF) -chdir=infra init -backend=false -input=false >/dev/null && $(TF) -chdir=infra validate

.PHONY: format
format: ## Auto-format backend and frontend
	cd back && uv run ruff check --fix . && uv run ruff format .
	cd front && npm run format

##@ AWS backend (Lambda + Aurora Serverless v2 via CloudFormation)

.PHONY: aws-check
aws-check: ## Verify AWS credentials from .env work
	@aws sts get-caller-identity --query '[Account, Arn]' --output text \
	  || { echo "AWS credentials missing/invalid: set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY in .env"; exit 1; }

.PHONY: aws-backend-deploy
aws-backend-deploy: aws-check aws-backend-ecr aws-backend-push aws-backend-stack aws-backend-migrate ## Deploy backend: ECR, image, Aurora, Lambda + function URL, migrations
	@echo
	@echo "API:      $(API_URL)"
	@echo "API docs: $(call backend_output,ApiDocsUrl)"

.PHONY: aws-backend-ecr
aws-backend-ecr: ## Create/update the ECR repository stack
	$(call clear_failed_stack,$(BACKEND_ECR_STACK))
	aws cloudformation deploy --stack-name $(BACKEND_ECR_STACK) --template-file infra/backend-ecr.yaml \
	  --parameter-overrides ProjectName=$(PROJECT) --tags $(STACK_TAGS) --no-fail-on-empty-changeset

.PHONY: aws-backend-login
aws-backend-login: ## Log Docker in to ECR
	@test -n "$(ECR_URI)" || { echo "ECR repository not found: run \`make aws-backend-ecr\` first (and check AWS credentials in .env)"; exit 1; }
	aws ecr get-login-password | docker login --username AWS --password-stdin $(ECR_REGISTRY)

.PHONY: aws-backend-push
aws-backend-push: aws-backend-login ## Build the Lambda image for linux/$(ARCH) and push it with tag $(TAG)
	docker buildx build --platform linux/$(ARCH) --provenance=false -f back/Dockerfile.lambda \
	  -t $(ECR_URI):$(TAG) -t $(ECR_URI):latest --push back

.PHONY: aws-backend-stack
aws-backend-stack: ## Create/update the backend stack (VPC, Aurora, Lambda) with image tag $(TAG); KEEP_IMAGE=1 keeps the current image
	$(call clear_failed_stack,$(BACKEND_STACK))
	@test -n "$(ECR_URI)" || { echo "ECR repository not found: run \`make aws-backend-ecr\` first (and check AWS credentials in .env)"; exit 1; }
	@test -n "$(COGNITO_POOL_ID)" || { echo "Cognito not found: run \`make infra-init\`, and check that HCP Terraform has applied infra/"; exit 1; }
	@# The function has no internet route, so the pool's signing keys are passed in with the stack.
	jwks=$$(curl -fsS "$(call tf_output,issuer)/.well-known/jwks.json") && \
	aws cloudformation deploy --stack-name $(BACKEND_STACK) --template-file infra/backend.yaml \
	  --capabilities CAPABILITY_IAM --no-fail-on-empty-changeset --tags $(STACK_TAGS) \
	  --parameter-overrides ProjectName=$(PROJECT) $(if $(KEEP_IMAGE),,ImageUri=$(ECR_URI):$(TAG)) \
	    Architecture=$(LAMBDA_ARCH) "CorsOrigins=$(CORS_ORIGINS_AWS)" \
	    CognitoUserPoolId=$(COGNITO_POOL_ID) CognitoClientId=$(COGNITO_CLIENT) "CognitoJwks=$$jwks" \
	    $(BACKEND_PARAMS_ARGS)

.PHONY: aws-backend-migrate
aws-backend-migrate: ## Run Alembic migrations (and seeding) inside the Lambda
	@resp=$$(mktemp); \
	err=$$(aws lambda invoke --function-name $(BACKEND_FUNCTION) --cli-binary-format raw-in-base64-out \
	  --payload '{"action": "migrate"}' --cli-read-timeout 0 --query FunctionError --output text "$$resp"); \
	echo "Migrations: $$(cat "$$resp")"; rm -f "$$resp"; \
	[ "$$err" = None ] || { echo "Migration failed ($$err): make aws-backend-logs"; exit 1; }

.PHONY: aws-backend-outputs
aws-backend-outputs: ## Show backend stack outputs (API URL, DB endpoint, ...)
	@aws cloudformation describe-stacks --stack-name $(BACKEND_STACK) \
	  --query "Stacks[0].Outputs[].[OutputKey, OutputValue]" --output table

.PHONY: aws-backend-status
aws-backend-status: ## Show Lambda and Aurora status
	@aws lambda get-function-configuration --function-name $(BACKEND_FUNCTION) \
	  --query "{state:State, lastUpdate:LastUpdateStatus, image:CodeSha256, memory:MemorySize, timeout:Timeout}" --output yaml
	@aws rds describe-db-clusters --db-cluster-identifier $(PROJECT)-db \
	  --query "DBClusters[0].{status:Status, capacity:ServerlessV2ScalingConfiguration}" --output yaml

.PHONY: aws-backend-logs
aws-backend-logs: ## Tail backend logs from CloudWatch
	aws logs tail /aws/lambda/$(BACKEND_FUNCTION) --follow --since 30m

.PHONY: aws-backend-health
aws-backend-health: ## Call /api/health on the function URL (the first call after a pause wakes Aurora, ~15 s)
	curl -fsS --max-time 60 $(API_URL)api/health && echo

.PHONY: aws-backend-destroy
aws-backend-destroy: aws-check ## Delete backend stacks (a final Aurora snapshot is kept)
	@read -p "Delete stacks $(BACKEND_STACK) and $(BACKEND_ECR_STACK) in $(AWS_REGION)? [y/N] " ok && [ "$$ok" = y ]
	aws cloudformation delete-stack --stack-name $(BACKEND_STACK)
	aws cloudformation wait stack-delete-complete --stack-name $(BACKEND_STACK)
	aws cloudformation delete-stack --stack-name $(BACKEND_ECR_STACK)
	aws cloudformation wait stack-delete-complete --stack-name $(BACKEND_ECR_STACK)
	@echo "Done. Remove the final snapshot with: aws rds describe-db-cluster-snapshots --snapshot-type manual"

##@ AWS frontend (S3 + CloudFront on the flat-rate Free plan, built with the backend URL)

.PHONY: aws-frontend-deploy
aws-frontend-deploy: aws-check aws-frontend-stack aws-frontend-publish aws-frontend-cors ## Deploy frontend: stack, build with the API URL, upload, allow its origin in the API and Cognito
	@echo
	@echo "Site:  $(call frontend_output,SiteUrl)"
	@echo "Login: $(call frontend_output,SiteUrl)/login/"

.PHONY: aws-frontend-stack
aws-frontend-stack: ## Create/update the frontend stack (S3, CloudFront + WAF on the Free plan, custom domain once its certificate is issued)
	$(call clear_failed_stack,$(FRONTEND_STACK))
	aws cloudformation deploy --stack-name $(FRONTEND_STACK) --template-file infra/frontend.yaml \
	  --no-fail-on-empty-changeset --tags $(STACK_TAGS) \
	  --parameter-overrides ProjectName=$(PROJECT) PricingPlan=$(CLOUDFRONT_PLAN) \
	    $(or $(FRONTEND_DOMAIN_ARGS),CertificateArn= DomainName= HostedZoneId=)

.PHONY: aws-frontend-publish
aws-frontend-publish: ## Build the SPA with VITE_API_URL=<function URL>, upload it, invalidate CloudFront
	@api="$(API_URL)"; bucket="$(call frontend_output,BucketName)"; dist="$(call frontend_output,DistributionId)"; \
	[ -n "$$api" ] || { echo "Backend not deployed: run \`make aws-backend-deploy\` first"; exit 1; }; \
	[ -n "$$bucket" ] || { echo "Frontend stack not found: run \`make aws-frontend-stack\` first"; exit 1; }; \
	[ -n "$(COGNITO_POOL_ID)" ] || { echo "Cognito not found: run \`make infra-init\`"; exit 1; }; \
	echo "Building frontend with VITE_API_URL=$$api" && \
	(cd front && npm ci --no-audit --no-fund && VITE_API_URL="$$api" \
	  VITE_COGNITO_REGION=$(AWS_REGION) VITE_COGNITO_USER_POOL_ID=$(COGNITO_POOL_ID) \
	  VITE_COGNITO_CLIENT_ID=$(COGNITO_CLIENT) VITE_COGNITO_DOMAIN=$(call tf_output,hosted_ui_domain) \
	  VITE_PARSER_URL="$(call tf_output,parser_url)" npm run build) && \
	aws s3 sync front/dist "s3://$$bucket" --delete --exclude index.html \
	  --cache-control "public,max-age=31536000,immutable" && \
	aws s3 cp front/dist/index.html "s3://$$bucket/index.html" --cache-control "no-cache" && \
	aws cloudfront create-invalidation --distribution-id "$$dist" --paths "/*" \
	  --query "Invalidation.Status" --output text

.PHONY: aws-frontend-cors
aws-frontend-cors: ## Allow the frontend's origins in the backend's CORS settings (keeps the current image); Cognito and the parser follow in the next HCP Terraform run
	@$(MAKE) --no-print-directory aws-backend-stack KEEP_IMAGE=1
	@echo "Cognito redirect URLs and the parser's CORS come from the frontend stack's SiteOrigins in infra/:"
	@echo "start a run in HCP Terraform (or push a change to infra/) to pick up new origins."

.PHONY: aws-frontend-outputs
aws-frontend-outputs: ## Show frontend stack outputs (site URL, bucket, distribution)
	@aws cloudformation describe-stacks --stack-name $(FRONTEND_STACK) \
	  --query "Stacks[0].Outputs[].[OutputKey, OutputValue]" --output table

.PHONY: aws-frontend-destroy
aws-frontend-destroy: aws-check ## Empty the bucket and delete the frontend stack
	@read -p "Delete stack $(FRONTEND_STACK) in $(AWS_REGION)? [y/N] " ok && [ "$$ok" = y ]
	@bucket="$(call frontend_output,BucketName)"; [ -z "$$bucket" ] || aws s3 rm "s3://$$bucket" --recursive --quiet
	aws cloudformation delete-stack --stack-name $(FRONTEND_STACK)
	aws cloudformation wait stack-delete-complete --stack-name $(FRONTEND_STACK)

##@ AWS frontend custom domain (FRONTEND_DOMAIN, optional)

.PHONY: aws-frontend-cert
aws-frontend-cert: aws-check ## Request (or reuse) the ACM certificate for FRONTEND_DOMAIN (us-east-1) and set up DNS validation
	@$(CERT_SH) request $(FRONTEND_DOMAIN)

.PHONY: aws-frontend-cert-status
aws-frontend-cert-status: ## Show the certificate status and its DNS validation record
	@$(CERT_SH) status $(FRONTEND_DOMAIN)

.PHONY: aws-frontend-https
aws-frontend-https: aws-frontend-cert ## Attach FRONTEND_DOMAIN: wait for the certificate, add it to CloudFront, update CORS, set up DNS
	@$(CERT_SH) wait $(FRONTEND_DOMAIN)
	@$(MAKE) --no-print-directory aws-frontend-stack
	@$(MAKE) --no-print-directory aws-frontend-cors
	@$(MAKE) --no-print-directory aws-frontend-dns

.PHONY: aws-frontend-dns
aws-frontend-dns: ## Show the DNS record that points FRONTEND_DOMAIN at CloudFront
	@if [ -n "$(FRONTEND_ZONE_ID)" ]; then \
	  echo "Route 53 alias $(FRONTEND_DOMAIN) -> CloudFront is managed by stack $(FRONTEND_STACK) (zone $(FRONTEND_ZONE_ID))."; \
	else \
	  echo "Add this record at the DNS provider of $(FRONTEND_DOMAIN):"; echo; \
	  echo "  Type:  CNAME"; echo "  Name:  $(FRONTEND_DOMAIN)"; \
	  echo "  Value: $(call frontend_output,DistributionDomain)"; \
	fi
	@echo; echo "Site: $(call frontend_output,SiteUrl)   (check: make aws-frontend-https-check)"

.PHONY: aws-frontend-https-check
aws-frontend-https-check: ## Check that https://FRONTEND_DOMAIN answers
	@echo "DNS: $$(dig +short $(FRONTEND_DOMAIN) | tr '\n' ' ')"
	curl -fsS -o /dev/null -w "%{http_code} %{url_effective}\n" https://$(FRONTEND_DOMAIN)/

##@ Infrastructure as code (Terraform in infra/: Cognito, weekly report, agenda parser)

# Plans and applies run in HCP Terraform, started by a push or a merge to main; there is no
# `terraform apply` here. The laptop only inits, formats, validates, plans and reads outputs.

.PHONY: infra-init
infra-init: ## Connect infra/ to its HCP Terraform workspace (needs `terraform login` once)
	$(TF) -chdir=infra init -input=false

.PHONY: infra-fmt
infra-fmt: ## Format the Terraform files
	$(TF) -chdir=infra fmt -recursive

.PHONY: infra-validate
infra-validate: ## Check syntax, types and references (touches nothing in the cloud)
	$(TF) -chdir=infra validate

.PHONY: infra-plan
infra-plan: ## Speculative plan in HCP Terraform with the local files (nothing is applied)
	$(TF) -chdir=infra plan -input=false

.PHONY: infra-outputs
infra-outputs: ## Show the Terraform outputs (pool and client IDs, parser URL, queues, ...)
	$(TF) -chdir=infra output

##@ AWS auth (Cognito user pool with managed login: email + password and Google; infra/auth.tf)

.PHONY: aws-cognito-env
aws-cognito-env: ## Print the .env lines for the deployed user pool (replace the empty COGNITO_* ones)
	@test -n "$(COGNITO_POOL_ID)" || { echo "Cognito not found: run \`make infra-init\` first"; exit 1; }
	@echo
	@echo "Add to .env (replacing the empty COGNITO_* lines):"
	@echo
	@echo "COGNITO_REGION=$(AWS_REGION)"
	@echo "COGNITO_USER_POOL_ID=$(COGNITO_POOL_ID)"
	@echo "COGNITO_CLIENT_ID=$(COGNITO_CLIENT)"
	@echo "COGNITO_DOMAIN=$(call tf_output,hosted_ui_domain)"
	@echo

.PHONY: aws-cognito-google
aws-cognito-google: ## Print the origin and redirect URI to enter in the Google OAuth client
	@domain="$(PROJECT)-$$(aws sts get-caller-identity --query Account --output text).auth.$(AWS_REGION).amazoncognito.com"; \
	echo "Google Cloud > Google Auth Platform > Clients > Web application:"; \
	echo "  Authorised JavaScript origin: https://$$domain"; \
	echo "  Authorised redirect URI:      https://$$domain/oauth2/idpresponse"

##@ AWS weekly report (EventBridge Scheduler -> SQS -> builder Lambda -> S3 -> mailer Lambda -> SES; infra/reports.tf)

# ISO week for report-now / report-local, e.g. 2026-W39; empty = the previous week.
WEEK             ?=

.PHONY: report-now
report-now: ## Ask for a report now: an SQS message for WEEK (e.g. WEEK=2026-W39; empty = last week)
	@url="$(call tf_output,report_queue_url)"; \
	[ -n "$$url" ] || { echo "Report queue not found: run \`make infra-init\` first"; exit 1; }; \
	body='{"week": $(if $(WEEK),"$(WEEK)",null), "source": "make"}'; \
	echo "Sending $$body"; \
	aws sqs send-message --queue-url "$$url" --message-body "$$body" --query MessageId --output text

.PHONY: report-local
report-local: ## Print WEEK's report built from the local compose database (needs `make start`)
	docker compose exec -T backend python -m app.reports.weekly $(WEEK)

.PHONY: report-ls
report-ls: ## List the reports in the bucket
	aws s3 ls s3://$(call tf_output,reports_bucket)/reports/ --recursive

.PHONY: report-logs
report-logs: ## Show the builder's and the mailer's logs of the last hour
	@for fn in report-builder report-mailer; do \
	  echo "== $$fn"; aws logs tail /aws/lambda/$(PROJECT)-$$fn --since 1h --format short; \
	done

.PHONY: report-triggers
report-triggers: ## The "triggered" log lines of both functions (last 7 days): one per schedule, SQS message and S3 upload
	@for fn in report-builder report-mailer; do \
	  aws logs filter-log-events --log-group-name /aws/lambda/$(PROJECT)-$$fn \
	    --start-time $$(( ($$(date +%s) - 7*86400) * 1000 )) --filter-pattern '"triggered"' \
	    --query 'events[].message' --output text | tr '\t' '\n'; \
	done

.PHONY: report-queues
report-queues: ## Messages waiting in the queue and in the dead-letter queue
	@for url in "$(call tf_output,report_queue_url)" "$(call tf_output,report_dlq_url)"; do \
	  printf "%-50s " "$${url##*/}"; \
	  aws sqs get-queue-attributes --queue-url "$$url" \
	    --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
	    --query 'Attributes.[ApproximateNumberOfMessages, ApproximateNumberOfMessagesNotVisible]' \
	    --output text | awk '{print "waiting=" $$1 "  in flight=" $$2}'; \
	done

.PHONY: report-redrive
report-redrive: ## Move the messages in the dead-letter queue back to the queue (after fixing the cause)
	aws sqs start-message-move-task --source-arn $(call tf_output,report_dlq_arn) \
	  --destination-arn $(call tf_output,report_queue_arn)

##@ AI: Paste an agenda (Claude on Amazon Bedrock; function URL outside the VPC; infra/ai.tf)

# Bedrock model ID for `make llm-hello` / `make parse` on the laptop (on AWS: parser_model in infra/).
PARSER_MODEL ?= anthropic.claude-opus-5-5
# Text for `make parse`, or FILE=<path> to read it from a file.
TEXT         ?=
FILE         ?=

.PHONY: llm-hello
llm-hello: ## First call to Claude on Bedrock from the laptop: prints the answer, stop_reason and usage
	cd back && PARSER_MODEL=$(PARSER_MODEL) uv run python -m app.ai.hello

.PHONY: parse
parse: ## Parse TEXT="..." (or FILE=notes.txt) into an agenda from the laptop; prints the JSON and the usage
	@[ -n "$$TEXT" ] || [ -n "$(FILE)" ] || { echo 'Usage: make parse TEXT="Mon 10:00, pricing sync, 45 min ..." (or FILE=path)'; exit 1; }
	@if [ -n "$(FILE)" ]; then \
	  cd back && PARSER_MODEL=$(PARSER_MODEL) uv run python -m app.ai.agenda < "$(abspath $(FILE))"; \
	else \
	  cd back && PARSER_MODEL=$(PARSER_MODEL) uv run python -m app.ai.agenda "$$TEXT"; \
	fi

.PHONY: ai-logs
ai-logs: ## The parser's "agenda_parsed" log lines of the last 7 days: model, prompt version, tokens, latency, cost
	@aws logs filter-log-events --log-group-name /aws/lambda/$(PROJECT)-agenda-parser \
	  --start-time $$(( ($$(date +%s) - 7*86400) * 1000 )) --filter-pattern '"agenda_parsed"' \
	  --query 'events[].message' --output text | tr '\t' '\n'

##@ AWS (all parts)

.PHONY: aws-deploy
aws-deploy: aws-backend-deploy aws-frontend-deploy ## Deploy the CloudFormation parts: backend, then the frontend (Cognito, reports and the parser come from HCP Terraform)

.PHONY: aws-destroy
aws-destroy: aws-frontend-destroy aws-backend-destroy ## Delete the CloudFormation stacks (each asks first). Destroy infra/ first with a destroy run in HCP Terraform
	@echo "The Terraform resources (Cognito with every account, reports bucket, parser) are destroyed only by a destroy run in HCP Terraform."

##@ Google Cloud (Lab 9: gcp/ in its own HCP Terraform workspace meetings-gcp; see docs/gcp.md)

GCP_PROJECT ?= $(shell $(TF) -chdir=gcp output -raw image_repository 2>/dev/null | cut -d/ -f2)
GCP_REGION  ?= us-central1
GCP_REPO     = $(GCP_REGION)-docker.pkg.dev/$(GCP_PROJECT)/$(PROJECT)/backend
gcp_output   = $(shell $(TF) -chdir=gcp output -raw $(1) 2>/dev/null)
# Local stand-in for Cloud Run + Cloud SQL (`make gcp-local`), for the no-account route
GCP_LOCAL_NET := $(PROJECT)-gcp-local

.PHONY: gcp-init gcp-validate gcp-plan gcp-outputs gcp-push gcp-migrate gcp-frontend gcp-db-stop gcp-db-start gcp-health
gcp-init: ## Connect gcp/ to its HCP Terraform workspace (needs `terraform login` once; no Google credentials)
	$(TF) -chdir=gcp init

gcp-validate: ## Check gcp/ (formatting, syntax, types, references); touches nothing in the cloud
	$(TF) -chdir=gcp fmt -check -recursive
	$(TF) -chdir=gcp validate
	$(TF) -chdir=gcp/bootstrap init -backend=false -input=false >/dev/null
	$(TF) -chdir=gcp/bootstrap validate

gcp-plan: ## Plan gcp/ (needs the project and Google credentials: workspace dynamic credentials or gcloud ADC)
	$(TF) -chdir=gcp plan

gcp-outputs: ## Show the gcp/ outputs (API and site URLs, image repository, Cloud SQL instance)
	$(TF) -chdir=gcp output

gcp-push: ## Build the backend image (back/Dockerfile, no Lambda adapter) for linux/amd64 and push it to Artifact Registry
	@test -n "$(GCP_PROJECT)" || { echo "Set GCP_PROJECT=<project-id> (or apply gcp/ first)"; exit 1; }
	gcloud auth configure-docker $(GCP_REGION)-docker.pkg.dev --quiet
	docker build --platform linux/amd64 -t $(GCP_REPO):$(TAG) back
	docker push $(GCP_REPO):$(TAG)
	@echo "Now set backend_image = \"$(GCP_REPO):$(TAG)\" in the workspace and apply gcp/, then: make gcp-migrate"

gcp-migrate: ## Run Alembic migrations (and seeding) on Cloud SQL with the Cloud Run job
	gcloud run jobs execute $(call gcp_output,migrate_job) --region $(GCP_REGION) --project $(GCP_PROJECT) --wait

gcp-frontend: ## Build the SPA (same origin: /api is rewritten to Cloud Run) and deploy it to Firebase Hosting
	@# VITE_API_URL empty = same origin: Firebase Hosting rewrites /api/** to the Cloud Run service.
	@# Sign-in and the agenda parser still run on AWS, so their settings come from infra/ as before.
	cd front && npm ci --no-audit --no-fund && VITE_API_URL= \
	  VITE_COGNITO_REGION=$(AWS_REGION) VITE_COGNITO_USER_POOL_ID=$(COGNITO_POOL_ID) \
	  VITE_COGNITO_CLIENT_ID=$(COGNITO_CLIENT) VITE_COGNITO_DOMAIN=$(call tf_output,hosted_ui_domain) \
	  VITE_PARSER_URL="$(call tf_output,parser_url)" npm run build
	cd front && npx --yes firebase-tools@14 deploy --only hosting --project $(GCP_PROJECT)

gcp-health: ## Call /api/health through Firebase Hosting (reads the database)
	curl -fsS $(call gcp_output,site_url)/api/health; echo

gcp-db-stop: ## Stop Cloud SQL (no compute bill; storage and the idle public IPv4 still billed). Then set db_running = false in gcp/
	gcloud sql instances patch $(call gcp_output,db_instance) --activation-policy NEVER --project $(GCP_PROJECT) --quiet

gcp-db-start: ## Start the Cloud SQL instance again
	gcloud sql instances patch $(call gcp_output,db_instance) --activation-policy ALWAYS --project $(GCP_PROJECT) --quiet

.PHONY: gcp-local gcp-local-down
gcp-local: ## No-account route: run the Cloud Run image as Cloud Run would (PORT=8080) next to PostgreSQL, site on :5000
	docker network create $(GCP_LOCAL_NET) 2>/dev/null || true
	docker run -d --name $(PROJECT)-gcp-db --network $(GCP_LOCAL_NET) -e POSTGRES_USER=meetings \
	  -e POSTGRES_PASSWORD=meetings -e POSTGRES_DB=meetings postgres:16-alpine
	docker build -t $(PROJECT)-backend-cloudrun back
	until docker exec $(PROJECT)-gcp-db pg_isready -U meetings -d meetings >/dev/null 2>&1; do sleep 1; done
	@# What the Cloud Run job (gcp/run.tf, `make gcp-migrate`) does: migrations on the empty database
	docker run --rm --network $(GCP_LOCAL_NET) -e DB_HOST=$(PROJECT)-gcp-db -e DB_PASSWORD=meetings -e SEED=true \
	  $(PROJECT)-backend-cloudrun sh -c "alembic upgrade head && python -m app.seed"
	docker run -d --name $(PROJECT)-gcp-api --network $(GCP_LOCAL_NET) -e PORT=8080 -p 8080:8080 \
	  -e DB_HOST=$(PROJECT)-gcp-db -e DB_PASSWORD=meetings -e CORS_ORIGINS=http://localhost:5000 \
	  $(PROJECT)-backend-cloudrun
	cd front && VITE_API_URL=http://localhost:8080 npm run build
	docker run -d --name $(PROJECT)-gcp-site -p 5000:80 -v $(CURDIR)/front/dist:/usr/share/nginx/html:ro nginx:1.27-alpine
	@echo "Site: http://localhost:5000   API: http://localhost:8080/api/health"

gcp-local-down: ## Stop and remove the gcp-local containers and network
	-docker rm -f $(PROJECT)-gcp-site $(PROJECT)-gcp-api $(PROJECT)-gcp-db
	-docker network rm $(GCP_LOCAL_NET)

##@ Help

.PHONY: help
help: ## Show this help
	@awk 'BEGIN {FS = ":.*##"; printf "Usage: make \033[36m<target>\033[0m\n"} \
	  /^[a-zA-Z_.-]+:.*?##/ { printf "  \033[36m%-26s\033[0m %s\n", $$1, $$2 } \
	  /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) }' $(MAKEFILE_LIST)
