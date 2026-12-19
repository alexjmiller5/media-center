set shell := ["bash", "-euc"]

default:
    @just --list

# Poller tests
test:
    uv run pytest -m "not integration"

# All static analysis (read-only).
check:
    uv run ruff check . && uv run ruff format --check .

fmt:
    uv run ruff format . && uv run ruff check --fix .

# One poller ingestion on Modal
run:
    modal run app.py

# Stream logs from the deployed poller
logs:
    modal app logs media-center

# The modal CLI rejects process-substitution FIFOs, hence the stdin script.
# Push .env.tpl secrets into the poller's Modal secret store (no plaintext on disk).
sync-secrets:
    op inject -i .env.tpl | uv run scripts/sync_secrets.py media-center

# Poller fallback deploy; normally CI deploys on push to main
deploy: test sync-secrets
    uv run modal deploy app.py
