#!/usr/bin/env bash
# Run the OIDC e2e suite: Authentik with its database, an oauth2-proxy, the
# reverse-proxy and an echo backend; Playwright signs in through Authentik in
# Chromium and Firefox. Every secret of the stack is generated here for this
# run only.
# Usage: bash tests/run-oidc-e2e.sh [pytest-args...]
set -euo pipefail

COMPOSE="tests/e2e-oidc/docker-compose.yml"
cd "$(dirname "$0")/.."
# one stack per checkout, so the cleanup never removes the stack of another one
export COMPOSE_PROJECT_NAME="reverse-proxy-e2e-oidc-$(pwd | sha1sum | cut -c1-8)"

RP_AUTHENTIK_SECRET_KEY=$(openssl rand -hex 32)
RP_AUTHENTIK_DB_PASSWORD=$(openssl rand -hex 24)
RP_AUTHENTIK_ADMIN_PASSWORD=$(openssl rand -hex 24)
RP_OIDC_CLIENT_SECRET=$(openssl rand -hex 32)
# the oauth2-proxy takes a cookie secret of exactly 16, 24 or 32 bytes
RP_OIDC_COOKIE_SECRET=$(openssl rand -hex 16)
RP_USER_PASSWORD=$(openssl rand -hex 16)
RP_BASIC_PASSWORD=$(openssl rand -hex 16)
RP_BASIC_HASH=$(openssl passwd -apr1 -stdin <<< "${RP_BASIC_PASSWORD}")
export RP_AUTHENTIK_SECRET_KEY RP_AUTHENTIK_DB_PASSWORD RP_AUTHENTIK_ADMIN_PASSWORD RP_OIDC_CLIENT_SECRET \
    RP_OIDC_COOKIE_SECRET RP_USER_PASSWORD RP_BASIC_PASSWORD RP_BASIC_HASH

cleanup() {
    docker compose -f "$COMPOSE" down -v --remove-orphans 2>/dev/null || true
}
trap cleanup EXIT

echo "==> Clean start (removing stale volumes/containers)..."
cleanup

echo "==> Building test stack..."
docker compose -f "$COMPOSE" build --quiet

echo "==> Starting Authentik, oauth2-proxy, proxies and backend..."
docker compose -f "$COMPOSE" up -d --remove-orphans

echo "==> Running tests..."
EXIT=0
docker compose -f "$COMPOSE" run --build --rm test-runner pytest -v --tb=short "$@" || EXIT=$?

if [[ $EXIT -ne 0 ]]; then
    echo "==> Collecting logs on failure..."
    docker compose -f "$COMPOSE" logs --tail 80 2>&1
fi

exit $EXIT
