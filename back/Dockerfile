FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

COPY --from=ghcr.io/astral-sh/uv:latest /uv /bin/uv

WORKDIR /app

COPY pyproject.toml .
RUN uv pip install --system --no-cache -r pyproject.toml

COPY . .

# The same image runs in Docker Compose and on Google Cloud Run: it serves HTTP on $PORT (Cloud Run
# sets PORT=8080; locally it defaults to 8000). No Lambda adapter. Migrations are not run here:
# Compose runs them in its `command`, Cloud Run in a separate job (gcp/run.tf, `make gcp-migrate`),
# so a cold start never waits for Alembic and two instances never migrate at once.
ENV PORT=8000
EXPOSE 8000

CMD ["sh", "-c", "exec uvicorn app.main:app --host 0.0.0.0 --port \"$PORT\" --proxy-headers --forwarded-allow-ips='*'"]
