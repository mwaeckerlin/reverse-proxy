#!/usr/bin/env bash
# Run the OIDC e2e suite: Authentik with its database, an oauth2-proxy, the
# reverse-proxy and an echo backend; Playwright signs in through Authentik in
# Chromium and Firefox. Every secret of the stack is generated here for this
# run only.
# Usage: bash tests/run-oidc-e2e.sh [pytest-args...]
set -euo pipefail

COMPOSE_FILE="tests/e2e-oidc/docker-compose.yml"
cd "$(dirname "$0")/.."

source tests/stack.sh
stack_use reverse-proxy-oidc-e2e
COMPOSE=(docker compose -f "${COMPOSE_FILE}")
# the image under test, built by this run from this checkout under its own tag
export E2E_IMAGE="reverse-proxy-test:oidc-${E2E_OWNER}"
STACK_DOWN_ARGS=(--rmi local)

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

# the stack with its derived images, then the images under test of this checkout;
# a stack of another owner stays
cleanup() {
    stack_down && stack_image_rm "${E2E_IMAGE}" "${COMPOSE_PROJECT_NAME}-test-runner"
}
stack_down || exit 1
STACK_CLEANUP=cleanup
trap stack_finish EXIT

echo "==> Building test stack..."
"${COMPOSE[@]}" build --quiet || exit 1

echo "==> Starting Authentik, oauth2-proxy, proxies and backend..."
"${COMPOSE[@]}" up -d --remove-orphans || exit 1

echo "==> Running tests..."
EXIT=0
"${COMPOSE[@]}" run --build --rm test-runner pytest -v --tb=short "$@" || EXIT=$?

if [[ $EXIT -ne 0 ]]; then
    echo "==> Collecting logs on failure..."
    "${COMPOSE[@]}" logs --tail 80 2>&1
fi

exit $EXIT
