#!/usr/bin/env bash
# Run the full reverse-proxy e2e test suite: build the proxy image, bring up the
# backends and one proxy per configuration source (environment, file, mixed,
# basic-auth, live reload), and check forwarding, redirects, the maintenance
# page, basic-auth, the configuration sources, the startup contract and the
# PROXY protocol listeners and X-Forwarded-For with their access log.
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

# test_proxy_protocol.py sent these client addresses in PROXY headers; the proxy
# that trusts the test runner logs them, the one that does not logs the runner
echo "==> Checking the access logs of the PROXY protocol listeners..."
if ! TRUSTED_LOG=$("${COMPOSE[@]}" logs --no-log-prefix revproxy-proxy-protocol 2>&1) \
    || ! UNTRUSTED_LOG=$("${COMPOSE[@]}" logs --no-log-prefix revproxy-proxy-untrusted 2>&1); then
    echo "FAIL: proxy_protocol_access_log: the logs of the PROXY protocol proxies could not be read"
    EXIT=1
else
    for address in 203.0.113.7 198.51.100.9 2001:db8::7; do
        if ! grep -qF "remote: { addr: \"${address}\" }" <<< "${TRUSTED_LOG}"; then
            echo "FAIL: proxy_protocol_access_log: revproxy-proxy-protocol logs no request from ${address}"
            EXIT=1
        fi
    done
    if grep -qF '203.0.113.99' <<< "${UNTRUSTED_LOG}" \
        || ! grep -qE 'remote: \{ addr: "[0-9]{1,3}(\.[0-9]{1,3}){3}" \}' <<< "${UNTRUSTED_LOG}"; then
        echo "FAIL: proxy_protocol_access_log: revproxy-proxy-untrusted must log the address of the test runner, never the one of its PROXY header"
        EXIT=1
    fi
    # the X-Forwarded-For requests of test_proxy_protocol.py
    if ! grep -qF 'remote: { addr: "203.0.113.21" }' <<< "${UNTRUSTED_LOG}" \
        || grep -qF '203.0.113.22' <<< "${UNTRUSTED_LOG}" \
        || grep -qF '203.0.113.23' <<< "${TRUSTED_LOG}"; then
        echo "FAIL: forwarded_access_log: only the proxy that trusts X-Forwarded-For on 8080 logs its address, and never on the PROXY port"
        EXIT=1
    fi
fi

if [[ $EXIT -ne 0 ]]; then
    echo "==> Collecting logs on failure..."
    "${COMPOSE[@]}" logs 2>&1 | tail -160
fi

exit $EXIT
