#!/usr/bin/env bash
# Run the full reverse-proxy e2e test suite: build the proxy image, bring up the
# backends and one proxy per configuration source (environment, file, mixed,
# basic-auth, live reload), and check forwarding, redirects, the maintenance
# page, basic-auth, the configuration sources and the startup contract.
# Usage: bash tests/run-e2e.sh [pytest-args...]
set -euo pipefail

COMPOSE_FILE="tests/e2e/docker-compose.yml"
cd "$(dirname "$0")/.."

source tests/stack.sh
stack_use reverse-proxy-e2e
COMPOSE=(docker compose -f "${COMPOSE_FILE}")
# the image under test, built by this run from this checkout under its own tag
export E2E_IMAGE="reverse-proxy-test:e2e-${E2E_OWNER}"
STACK_DOWN_ARGS=(--rmi local)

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

echo "==> Starting backends and proxies..."
# Everything except the profiled test-runner.
"${COMPOSE[@]}" up -d --remove-orphans || exit 1

echo "==> Running tests..."
# --build so the profiled test-runner (skipped by `compose build`) always ships
# the current test files.
EXIT=0
"${COMPOSE[@]}" run --build --rm test-runner "$@" || EXIT=$?

if [[ $EXIT -ne 0 ]]; then
    echo "==> Collecting logs on failure..."
    "${COMPOSE[@]}" logs 2>&1 | tail -160
fi

exit $EXIT
