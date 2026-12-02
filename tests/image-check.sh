#!/usr/bin/env bash
# Runs a contract against the image that this run builds for this checkout,
# under a tag of its own, so another checkout that builds the product tag in
# between cannot change what is checked. The lock of the stack is held from the
# build to the removal of the tag, and the tag is shared with the e2e runner.
#
# Usage: tests/image-check.sh image|config

set -uo pipefail
cd "$(dirname "$0")/.."

case "${1:-}" in
    image) CONTRACT=image-contract.sh ;;
    config) CONTRACT=config-contract.sh ;;
    *) echo "usage: tests/image-check.sh image|config" >&2; exit 2 ;;
esac

source tests/stack.sh
stack_use reverse-proxy-e2e
export E2E_IMAGE="reverse-proxy-test:e2e-${E2E_OWNER}"
COMPOSE=(docker compose -f tests/e2e/docker-compose.yml)

# the private tags go away on every way out of this script, a signal included: bash runs
# the trap when the build or the contract in the foreground has ended, so nothing uses a
# tag any more when it goes; the status of the failure or of the signal stays, and a lookup or
# a removal that fails turns a green run red
IMAGES=("${E2E_IMAGE}")
finish() {
    local status=$?
    # the cleanup holds the lock: a second INT or TERM must not end it, so both are ignored until it is done
    trap '' INT TERM
    trap - EXIT
    if ! stack_image_rm "${IMAGES[@]}"; then
        echo "the images of this check could not be removed" >&2
        [[ ${status} -eq 0 ]] && status=1
    fi
    exit "${status}"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

STATUS=0
"${COMPOSE[@]}" build --quiet reverse-proxy || STATUS=1
if [[ ${STATUS} -eq 0 ]]; then
    bash "tests/${CONTRACT}" "${E2E_IMAGE}"
    STATUS=$?
fi
exit "${STATUS}"
