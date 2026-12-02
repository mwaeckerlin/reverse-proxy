#!/usr/bin/env bash
# Contract: every helper image and container of the tests runs unprivileged.
#
# A Dockerfile below the directory ends with a USER that is not root after its last
# FROM (a later USER root fails), unless it sets no USER and derives from the product under test (`mwaeckerlin/...` or the build argument
# BASE_IMAGE), whose own user the e2e suite asserts. A compose service that
# starts a foreign image, without `build:`, sets `user:`; an explicit `user:` that is
# root fails, whatever the image or the Dockerfile sets; a service of the
# product under test (`mwaeckerlin/...` or an E2E_ image variable) keeps the
# user of the product.
#
# A service that cannot run unprivileged says why in a comment of its own and names the decision of the owner that
# allows it, `    # root-required: <reason> (decision: <YYYY-MM-DD> <where he decided it>)`; the contract
# names that exception. A reason without that decision fails: a comment is no authorization.
#
# A measurement that fails counts: a DIRECTORY that does not exist ends the contract with status 2, a search below it
# that fails or a file that cannot be read fails a case, and a directory without any Dockerfile and any compose file
# fails too, because a scan that finds nothing proves nothing; no directory is allowed to be empty.
#
# Usage: tests/unprivileged-contract.sh [DIRECTORY]   (default: tests/)

set -uo pipefail
DIR="${1:-$(dirname "$(realpath "$0")")}"
if [[ ! -d "${DIR}" ]]; then
    echo "tests/unprivileged-contract.sh: «${DIR}» is not a directory, so nothing was checked" >&2
    exit 2
fi

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

_root() {
    local user="${1%%:*}"
    [[ -z "${user}" || "${user}" == root || "${user}" == 0 ]]
}

# the Dockerfile ends with a non-root USER after its last FROM, or derives from the product
_dockerfile() {
    local file="$1" name last_from="" user="" keyword rest text
    name="dockerfile_$(basename "$(dirname "${file}")")_$(basename "${file}")"
    if ! text=$(< "${file}"); then
        _fail "${name}_is_read" "${file} could not be read"
        return
    fi
    while read -r keyword rest; do
        case "${keyword^^}" in
            FROM) last_from="${rest%% *}"; user="" ;;
            USER) user="${rest%% *}" ;;
        esac
    done <<< "${text}"
    if [[ -n "${user}" ]] && _root "${user}"; then
        _fail "${name}_ends_with_a_non_root_user" "${file} ends with USER '${user}' on ${last_from}"
        return
    fi
    case "${last_from}" in
        mwaeckerlin/* | '${BASE_IMAGE}')
            _pass "${name}_derives_from_the_product"
            return ;;
    esac
    if [[ -n "${user}" ]]; then
        _pass "${name}_ends_with_a_non_root_user"
    else
        _fail "${name}_ends_with_a_non_root_user" "${file} sets no USER on ${last_from}"
    fi
}

# a compose file: every service that starts a foreign image sets user:
_compose() {
    local file="$1" line service="" image="" user_value="" root_reason="" root_decision="" has_build=0 has_user=0 in_services=0
    local base text
    base="$(basename "$(dirname "${file}")")_$(basename "${file}")"
    if ! text=$(< "${file}"); then
        _fail "compose_${base}_is_read" "${file} could not be read"
        return
    fi
    _service_end() {
        [[ -n "${service}" ]] || return 0
        if [[ -n "${root_reason}" && ${has_user} -eq 0 && -z "${root_decision}" ]]; then
            _fail "compose_${base}_${service}_root_exception_has_a_decision" "${file}: service ${service} runs as root for «${root_reason}» and names no decision; add (decision: <YYYY-MM-DD> <where it was decided>)"
        elif [[ -n "${root_reason}" && ${has_user} -eq 0 ]]; then
            # a service that cannot run unprivileged says why and names the decision that allows it
            _pass "compose_${base}_${service}_documented_root_exception_(${root_reason}; decision ${root_decision})"
        elif [[ ${has_user} -eq 1 ]]; then
            # an explicit user: decides, whatever the image or the Dockerfile sets
            if _root "${user_value}"; then
                _fail "compose_${base}_${service}_sets_user" "${file}: service ${service} sets user: '${user_value}', which is root"
            else
                _pass "compose_${base}_${service}_runs_as_the_user_it_sets"
            fi
        elif [[ -z "${image}" || ${has_build} -eq 1 ]]; then
            _pass "compose_${base}_${service}_built_here"
        else
            case "${image}" in
                mwaeckerlin/* | '${E2E_'*)
                    _pass "compose_${base}_${service}_keeps_the_user_of_the_product" ;;
                *)
                    _fail "compose_${base}_${service}_sets_user" "${file}: service ${service} runs the foreign image ${image} without user:" ;;
            esac
        fi
        service=""; image=""; has_build=0; has_user=0; user_value=""; root_reason=""; root_decision=""
    }
    while IFS= read -r line; do
        if [[ "${line}" =~ ^\ \ \ \ \#\ root-required:\ *(.+)\ \(decision:\ ([0-9]{4}-[0-9]{2}-[0-9]{2})\ +([^\)]+)\)$ ]]; then
            root_reason="${BASH_REMATCH[1]}"
            root_decision="${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
            continue
        fi
        if [[ "${line}" =~ ^\ \ \ \ \#\ root-required:\ *(.+)$ ]]; then
            root_reason="${BASH_REMATCH[1]}"
            root_decision=""
            continue
        fi
        if [[ "${line}" =~ ^[A-Za-z] ]]; then
            _service_end
            [[ "${line}" == "services:"* ]] && in_services=1 || in_services=0
            continue
        fi
        [[ ${in_services} -eq 1 ]] || continue
        if [[ "${line}" =~ ^\ \ ([A-Za-z0-9_-]+):[[:space:]]*$ ]]; then
            _service_end
            service="${BASH_REMATCH[1]}"
        elif [[ "${line}" =~ ^\ \ \ \ image:\ *(.*)$ ]]; then
            image="${BASH_REMATCH[1]}"
        elif [[ "${line}" =~ ^\ \ \ \ build: ]]; then
            has_build=1
        elif [[ "${line}" =~ ^\ \ \ \ user:\ *(.*)$ ]]; then
            has_user=1
            user_value="${BASH_REMATCH[1]}"
            user_value="${user_value//\"/}"
            user_value="${user_value//\'/}"
        fi
    done <<< "${text}"
    _service_end
}

echo "==> Unprivileged contract: helper images and containers of ${DIR}"

CHECKED=0
for kind in dockerfile compose; do
    pattern='Dockerfile*'
    [[ "${kind}" == compose ]] && pattern='docker-compose*.yml'
    if ! LISTED=$(find "${DIR}" -name "${pattern}" -type f | sort); then
        _fail "scan_of_${kind}_files" "the search for ${pattern} below ${DIR} failed"
        continue
    fi
    while IFS= read -r file; do
        [[ -n "${file}" ]] || continue
        CHECKED=$((CHECKED + 1))
        "_${kind}" "${file}"
    done <<< "${LISTED}"
done
if [[ ${CHECKED} -eq 0 && ${FAIL} -eq 0 ]]; then
    _fail "directory_holds_a_dockerfile_or_a_compose_file" "${DIR} holds no Dockerfile and no compose file, so nothing was checked"
fi

echo ""
echo "==> Unprivileged contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
