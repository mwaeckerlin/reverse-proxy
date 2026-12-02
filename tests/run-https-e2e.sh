#!/usr/bin/env bash
# Run the HTTPS e2e suite: the reverse-proxy terminates TLS with a real
# certificate that mwaeckerlin/letsencrypt obtains from a local Pebble ACME test
# server. Verifies HTTPS serving, the HTTP->HTTPS switch on certificate arrival
# (certificate watch), and the presented certificate.
# Usage: bash tests/run-https-e2e.sh [pytest-args...]
set -euo pipefail

COMPOSE_FILE="tests/e2e-https/docker-compose.yml"
cd "$(dirname "$0")/.."

source tests/stack.sh
stack_use reverse-proxy-https-e2e
COMPOSE=(docker compose -f "${COMPOSE_FILE}")
# the images under test, built by this run from this checkout under their own tags
export E2E_IMAGE="reverse-proxy-test:https-${E2E_OWNER}"
export E2E_LETSENCRYPT_IMAGE="letsencrypt-test:https-${E2E_OWNER}"
STACK_DOWN_ARGS=(--rmi local)

# the stack with its derived images, then the images under test of this checkout;
# a stack of another owner stays
cleanup() {
    stack_down && stack_image_rm "${E2E_IMAGE}" "${E2E_LETSENCRYPT_IMAGE}" "${COMPOSE_PROJECT_NAME}-test-runner"
}
stack_down || exit 1
STACK_CLEANUP=cleanup
trap stack_finish EXIT

echo "==> Building test stack..."
"${COMPOSE[@]}" build --quiet || exit 1

echo "==> Starting Pebble, letsencrypt, proxy and backend..."
if ! "${COMPOSE[@]}" up -d --remove-orphans; then
    echo "==> The stack did not start; logs:"
    "${COMPOSE[@]}" logs --tail 40 2>&1
    exit 1
fi

echo "==> Running tests..."
EXIT=0
"${COMPOSE[@]}" run --build --rm test-runner "$@" || EXIT=$?

if [[ $EXIT -ne 0 ]]; then
    echo "==> Collecting logs on failure..."
    "${COMPOSE[@]}" logs 2>&1 | tail -200
fi

exit $EXIT
