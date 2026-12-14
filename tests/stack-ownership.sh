#!/usr/bin/env bash
# Ownership contract of tests/stack.sh and tests/run-e2e.sh, with a fake
# `docker` first in PATH: a stack is changed only when its containers were
# listed and every one of them carries this checkout's owner label, only while
# the lock of the stack is free, and a failed removal stops the runner before
# it starts anything. The fake docker records its calls; no stack is started.
#
# Usage: tests/stack-ownership.sh

set -uo pipefail
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
OWNER="$(printf '%s' "${ROOT}" | sha256sum | cut -c1-8)"
STACK=reverse-proxy-e2e
RUNNER=run-e2e.sh
# far above the seconds a run with the fake docker takes, far below a hang
LIMIT=120

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
mkdir "${WORK}/bin"
cat > "${WORK}/bin/docker" << 'FAKE'
#!/usr/bin/env bash
echo "$* [project=${COMPOSE_PROJECT_NAME:-}]" >> "${FAKE_DOCKER_LOG}"
[[ "$1" == compose && " $* " == *" build "* ]] && echo "env of the build: AUTHENTIK_VERSION=${AUTHENTIK_VERSION:-}" >> "${FAKE_DOCKER_LOG}"
# compose refuses a file whose ${VAR:?message} variable is unset or empty
if [[ "$1" == compose ]]; then
    args=("$@")
    for ((i = 0; i < ${#args[@]}; i++)); do
        [[ "${args[i]}" == -f ]] || continue
        for var in $(grep -o -E '\$\{[A-Za-z_][A-Za-z0-9_]*:\?' "${args[i+1]}" 2> /dev/null | tr -d '${:?'); do
            if [[ -z "${!var:-}" ]]; then
                echo "required variable ${var} is missing a value" >&2
                exit 1
            fi
        done
    done
fi
if [[ "$1" == ps ]]; then
    case "${FAKE_PS}" in
        fail) exit 1 ;;
        empty) ;;
        own) echo "c1 ${FAKE_OWNER}" ;;
        foreign) echo "c1 ffffffff" ;;
        unlabelled) echo "c1 " ;;
        mixed) echo "c1 ${FAKE_OWNER}"; echo "c2 ${FAKE_OWNER}"; echo "c3 " ;;
    esac
    # the listing of the containers of one invocation by its label: the container whose creation was never answered
    if [[ " $* " == *"invocation="* && -f "${FAKE_DOCKER_LOG}.pending" ]]; then
        cat "${FAKE_DOCKER_LOG}.pending"
        echo
    fi
fi
if [[ "$1" == compose && " $* " == *" down "* && "${FAKE_DOWN:-ok}" == fail ]]; then
    exit 1
fi
[[ "$1 $2" == "image rm" && -n "${FAKE_RM_SLEEP:-}" ]] && { sleep "${FAKE_RM_SLEEP}"; echo "removal finished" >> "${FAKE_DOCKER_LOG}"; }
if [[ "$1 $2" == "image rm" && "${FAKE_RM:-ok}" == fail ]]; then
    exit 1
fi
# a build that takes its time, for the signal that arrives while it runs
if [[ "$1" == compose && " $* " == *" build "* && -n "${FAKE_BUILD_SLEEP:-}" ]]; then
    sleep "${FAKE_BUILD_SLEEP}"
fi
# the id of a container the fake creates: all zeros, or distinct ones (FAKE_IDS=distinct) for a run that creates several
_new_id() {
    local n=0
    if [[ "${FAKE_IDS:-same}" == distinct ]]; then
        [[ -f "${FAKE_DOCKER_LOG}.ids" ]] && n=$(<"${FAKE_DOCKER_LOG}.ids")
        printf '%s' $((n + 1)) > "${FAKE_DOCKER_LOG}.ids"
    fi
    printf '%064d\n' "${n}"
}
# a creation whose answer never arrives: the container exists, its id is not reported
_partial() {
    printf '%064d' 9 > "${FAKE_DOCKER_LOG}.pending"
    echo "not an id"
}
# the commands of the contract scripts: create, remove, run and inspect
case "$1" in
    create)
        case "${FAKE_CREATE:-ok}" in
            fail) echo "Error response from daemon: create failed" >&2; exit 1 ;;
            conflict) echo 'Conflict. The container name "/fixed" is already in use by container "abc"' >&2; exit 1 ;;
            partial) _partial ;;
            *) _new_id ;;
        esac ;;
    rm)
        # FAKE_CONTAINER_RM=first fails the first removal only
        if [[ "${FAKE_CONTAINER_RM:-ok}" == first && ! -f "${FAKE_DOCKER_LOG}.rmfailed" ]]; then
            : > "${FAKE_DOCKER_LOG}.rmfailed"
            echo "Error: cannot remove" >&2
            exit 1
        fi
        [[ "${FAKE_CONTAINER_RM:-ok}" == fail ]] && { echo "Error: cannot remove" >&2; exit 1; }
        # the removal of the container whose creation was never answered
        [[ -f "${FAKE_DOCKER_LOG}.pending" && " $* " == *" $(<"${FAKE_DOCKER_LOG}.pending") "* ]] && rm -f "${FAKE_DOCKER_LOG}.pending" ;;
    run)
        [[ -n "${FAKE_RUN_SLEEP:-}" ]] && sleep "${FAKE_RUN_SLEEP}"
        [[ -n "${FAKE_RUN_STATUS:-}" ]] && exit "${FAKE_RUN_STATUS}"
        if [[ " $* " == *" -d "* ]]; then
            case "${FAKE_RUN_D:-ok}" in
                fail) echo "Error response from daemon: start failed" >&2; exit 1 ;;
                none) echo "not an id" ;;
                partial) _partial ;;
                *) _new_id ;;
            esac
            exit 0
        fi
        if [[ "${FAKE_RUN:-ok}" == config && " $* " == *" /usr/bin/envwrap "* ]]; then
            # envwrap + nginx -t of tests/config-contract.sh: every `-e VAR=value` is read
            # against the set the contract expects, a value outside it is refused by name
            args=("$@")
            for ((i = 0; i < ${#args[@]}; i++)); do
                [[ "${args[i]}" == -e ]] || continue
                name="${args[i+1]%%=*}"
                value="${args[i+1]#*=}"
                bad=0
                case "${name}" in
                    PHP_FPM_HOST) [[ "${value}" =~ ^[A-Za-z0-9._-]*$ ]] || bad=1 ;;
                    X_ROBOTS_TAG) [[ "${value}" == *'"'* ]] && bad=1 ;;
                    ROOT) [[ "${value}" == *'{'* || "${value}" == *'}'* ]] && bad=1 ;;
                    KEEPALIVE_TIMEOUT) [[ "${value}" == *'}'* ]] && bad=1 ;;
                    SPA_FALLBACK) [[ "${value}" == yes || "${value}" == no ]] || bad=1 ;;
                    PHP_FPM_PORT) [[ "${value}" =~ ^[0-9]+$ ]] || bad=1 ;;
                    CLIENT_MAX_BODY_SIZE) [[ "${value}" =~ ^[0-9]+[kKmM]?$ ]] || bad=1 ;;
                    FASTCGI_READ_TIMEOUT) [[ "${value}" =~ ^[0-9]+[smhd]?$ ]] || bad=1 ;;
                    WORKER_CONNECTIONS) [[ "${value}" =~ ^[0-9]+$ ]] || bad=1 ;;
                    DERIVED_VALUE) [[ "${value}" == *';'* || "${value}" == *'}'* || "${value}" == *"'"* || "${value}" == *$'\n'* ]] && bad=1 ;;
                esac
                if [[ ${bad} -eq 1 ]]; then
                    echo "invalid ${name} value"
                    exit 1
                fi
            done
            echo "configuration file /etc/nginx/nginx.conf test is successful"
            exit 0
        fi
        [[ "${FAKE_RUN:-ok}" == failwithoutput ]] && { printf '%s\n' "${FAKE_RUN_OUTPUT:-}"; exit 1; } ;;
    exec)
        [[ -n "${FAKE_EXEC_SLEEP:-}" ]] && sleep "${FAKE_EXEC_SLEEP}"
        [[ -n "${FAKE_EXEC_OUT:-}" ]] && printf '%s\n' "${FAKE_EXEC_OUT}"
        [[ -n "${FAKE_EXEC_STATUS:-}" ]] && exit "${FAKE_EXEC_STATUS}" ;;
    start) [[ "${FAKE_START:-ok}" == fail ]] && exit 1 ;;
    # the image of the Authentik release on ghcr: FAKE_MANIFEST=missing has none yet, fail cannot be looked up
    manifest)
        case "${FAKE_MANIFEST:-}" in
            missing) echo "manifest unknown" >&2; exit 1 ;;
            fail) echo "Get \"https://ghcr.io/v2/\": dial tcp: lookup ghcr.io: no such host" >&2; exit 1 ;;
        esac
        echo '{"schemaVersion": 2}' ;;
    inspect)
        [[ -n "${FAKE_INSPECT_SLEEP:-}" ]] && sleep "${FAKE_INSPECT_SLEEP}"
        printf '%s\n' "${FAKE_HEALTH:-healthy}" ;;
    logs) [[ "${FAKE_LOGS:-ok}" == fail ]] && { echo "Error: no such container"; exit 1; } ;;
    cp)
        d=$(mktemp -d)
        printf '%s' "${FAKE_CP_TEXT:-}" > "${d}/403.html"
        tar -cf - -C "${d}" 403.html
        rm -rf "${d}"
        [[ "${FAKE_CP:-ok}" == fail ]] && exit 1 ;;
    volume | network)
        if [[ "$2" == ls ]]; then
            mode="${FAKE_VOLUMES:-absent}"
            [[ "$1" == network ]] && mode="${FAKE_NETWORKS:-absent}"
            # the query is `--filter label=...` or `--filter name=...`; FAKE_VIA names the one that answers,
            # the other one is listed successfully and empty
            query="${4%%=*}"
            [[ "${FAKE_VIA:-both}" != both && "${FAKE_VIA}" != "${query}" ]] && exit 0
            case "${mode}" in
                fail) exit 1 ;;
                substring) echo "other-${COMPOSE_PROJECT_NAME}_x ffffffff" ;;
                own) echo "${COMPOSE_PROJECT_NAME}_x ${FAKE_OWNER}" ;;
                foreign) echo "${COMPOSE_PROJECT_NAME}_x ffffffff" ;;
                unlabelled) echo "${COMPOSE_PROJECT_NAME}_x " ;;
                mixed) echo "${COMPOSE_PROJECT_NAME}_x ${FAKE_OWNER}"; echo "${COMPOSE_PROJECT_NAME}_y " ;;
            esac
        fi ;;
    image)
        if [[ "$2" == inspect && " $* " == *" --format "* || "$2" == inspect && " $* " == *" -f "* ]]; then
            [[ -n "${FAKE_IMAGE_INSPECT_OUT:-}" ]] && { printf '%s\n' "${FAKE_IMAGE_INSPECT_OUT}"; exit 0; }
            [[ "${FAKE_INSPECT:-ok}" == failwithoutput ]] && { printf '%s\n' "${FAKE_INSPECT_OUTPUT:-}"; exit 1; }
        fi
        if [[ "$2" == ls ]]; then
            case "${FAKE_IMAGE_LS:-present}" in
                fail) exit 1 ;;
                absent) ;;
                *) echo "0123456789ab" ;;
            esac
        fi ;;
esac
exit 0
FAKE
chmod +x "${WORK}/bin/docker"
export PATH="${WORK}/bin:${PATH}"
export FAKE_DOCKER_LOG="${WORK}/docker.log"
export FAKE_OWNER="${OWNER}"
export E2E_LOCK_DIR="${WORK}/locks"
# the release lookup of tests/run-oidc-e2e.sh reads this answer instead of GitHub
printf '[{"tag_name": "version/2026.8.7", "draft": false, "prerelease": false}]\n' > "${WORK}/authentik-release.json"
export AUTHENTIK_RELEASES="file://${WORK}/authentik-release.json"

# a command of the fake log that changes a stack
_changed() { grep -q -E '^(compose .* )?(down|up|run|build|rm|kill|start|restart|exec|tag|save|image)( |$)' "${FAKE_DOCKER_LOG}"; }

# _helper <listing> <down>: stack_down of the helper under the fake listing
_helper() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS="$1" FAKE_DOWN="$2" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" "${STACK}" 2>&1)
    STATUS=$?
}

echo "==> Ownership contract: tests/stack.sh and tests/${RUNNER}"

# the own stack, and a successfully listed empty one, are removed under the project of the checkout
for listing in own empty; do
    _helper "${listing}" ok
    if [[ ${STATUS} -eq 0 ]] && grep -q "^compose -f x.yml down --volumes --remove-orphans \[project=${STACK}-${OWNER}\]" "${FAKE_DOCKER_LOG}"; then
        _pass "${listing}_stack_is_removed_under_the_project_of_the_checkout"
    else
        _fail "${listing}_stack_is_removed_under_the_project_of_the_checkout" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done

# a failing removal fails the helper
_helper own fail
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"failed"* ]]; then
    _pass "failed_removal_fails_the_helper"
else
    _fail "failed_removal_fails_the_helper" "exit ${STATUS}: ${OUTPUT}"
fi

# the final cleanup of a runner: it keeps the status of the work, and a green
# run turns red when the removal of the stack or of an image fails
# _finish <work-status> <down> <image-rm>: a runner trap around work that exits with <work-status>
_finish() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS=own FAKE_DOWN="$2" FAKE_RM="$3" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); cleanup() { stack_down && stack_image_rm img:1; }; STACK_CLEANUP=cleanup; trap stack_finish EXIT; exit "$3"' _ "${ROOT}" "${STACK}" "$1" 2>&1)
    STATUS=$?
}
_finish 0 ok ok
if [[ ${STATUS} -eq 0 ]]; then _pass "green_run_stays_green_after_a_clean_cleanup"; else _fail "green_run_stays_green_after_a_clean_cleanup" "exit ${STATUS}: ${OUTPUT}"; fi
_finish 0 fail ok
if [[ ${STATUS} -ne 0 ]]; then _pass "green_run_turns_red_when_the_stack_removal_fails"; else _fail "green_run_turns_red_when_the_stack_removal_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_finish 0 ok fail
if [[ ${STATUS} -ne 0 ]]; then _pass "green_run_turns_red_when_the_image_removal_fails"; else _fail "green_run_turns_red_when_the_image_removal_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_finish 3 fail fail
if [[ ${STATUS} -eq 3 ]]; then _pass "red_run_keeps_its_status_when_the_cleanup_fails"; else _fail "red_run_keeps_its_status_when_the_cleanup_fails" "exit ${STATUS}: ${OUTPUT}"; fi

# the runner keeps a stack it cannot list, one with a container of another
# owner, and one with a container without an owner label, also at the end of a list
for listing in fail foreign unlabelled mixed; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS="${listing}" bash "${ROOT}/tests/${RUNNER}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"could not be listed"* || "${OUTPUT}" == *"another owner or without an owner label"* ]]; then
        _pass "runner_keeps_the_stack_on_a_${listing}_listing"
    else
        _fail "runner_keeps_the_stack_on_a_${listing}_listing" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done

# a removal that fails at the start stops the runner before it builds or starts anything
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_PS=own FAKE_DOWN=fail bash "${ROOT}/tests/${RUNNER}" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 ]] && ! grep -q -E '^(compose .* )?(up|run|build|exec|tag|save|image)( |$)' "${FAKE_DOCKER_LOG}" && [[ "${OUTPUT}" == *"failed, so it may still stand"* ]]; then
    _pass "runner_does_not_start_after_a_failed_removal"
else
    _fail "runner_does_not_start_after_a_failed_removal" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi

# the variables the compose files require are defined before the first compose
# call, with none of them in the environment of the runner; the fake compose
# refuses a missing one like compose does
for variable in E2E_OWNER E2E_IMAGE E2E_LETSENCRYPT_IMAGE; do unset "${variable}"; done
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_PS=own FAKE_DOWN=fail bash "${ROOT}/tests/${RUNNER}" 2>&1)
if [[ "${OUTPUT}" != *"required variable"* ]] && grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}"; then
    _pass "runner_defines_the_required_variables_before_the_first_compose_call"
else
    _fail "runner_defines_the_required_variables_before_the_first_compose_call" "${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_PS=own bash "${ROOT}/tests/image-check.sh" image 2>&1)
if [[ "${OUTPUT}" != *"required variable"* ]] && grep -q -E '^compose .* build ' "${FAKE_DOCKER_LOG}"; then
    _pass "image_check_defines_the_required_variables_before_the_build"
else
    _fail "image_check_defines_the_required_variables_before_the_build" "${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi

# the lock of the stack is held: the runner touches nothing
mkdir -p "${E2E_LOCK_DIR}"
exec 8> "${E2E_LOCK_DIR}/e2e-${STACK}.lock"
flock -n 8
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_PS=own bash "${ROOT}/tests/${RUNNER}" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 ]] && [[ ! -s "${FAKE_DOCKER_LOG}" ]] && [[ "${OUTPUT}" == *"another command of the stack ${STACK}"* ]]; then
    _pass "runner_changes_nothing_while_the_lock_is_held"
else
    _fail "runner_changes_nothing_while_the_lock_is_held" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi
# the image check takes the same lock before it builds anything
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_PS=own bash "${ROOT}/tests/image-check.sh" image 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 ]] && [[ ! -s "${FAKE_DOCKER_LOG}" ]] && [[ "${OUTPUT}" == *"another command of the stack ${STACK}"* ]]; then
    _pass "image_check_builds_nothing_while_the_lock_is_held"
else
    _fail "image_check_builds_nothing_while_the_lock_is_held" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi
exec 8>&-

# _contract <name> <script> <image>...: the real contract script under the fake docker
# (environment of the call: FAKE_*); its output in OUTPUT, its status in STATUS
_contract() {
    : > "${FAKE_DOCKER_LOG}"
    rm -f "${FAKE_DOCKER_LOG}.ids" "${FAKE_DOCKER_LOG}.pending" "${FAKE_DOCKER_LOG}.rmfailed" "${FAKE_DOCKER_LOG}.built"
    OUTPUT=$(bash "${ROOT}/tests/$1" "${@:2}" 2>&1)
    STATUS=$?
}
# _expect_fail <case> <name-in-the-output>: the contract exits red and names the failed case
_expect_fail() {
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  $2"* ]]; then
        _pass "$1"
    else
        _fail "$1" "exit ${STATUS}, no FAIL for $2: ${OUTPUT: -400}"
    fi
}

# the check of unprivileged helpers, on fixtures of its own
_fixture() {
    rm -rf "${WORK}/fx" && mkdir -p "${WORK}/fx/$1"
    printf '%b' "$2" > "${WORK}/fx/$1/$3"
}
_unprivileged() {
    OUTPUT=$(bash "${ROOT}/tests/unprivileged-contract.sh" "${WORK}/fx" 2>&1)
    STATUS=$?
}
_fixture a 'FROM python:3.12-slim\nRUN true\n' Dockerfile
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  dockerfile_a_Dockerfile_ends_with_a_non_root_user"* ]]; then _pass "dockerfile_without_user_fails"; else _fail "dockerfile_without_user_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'FROM python:3.12-slim\nUSER root\n' Dockerfile
_unprivileged
if [[ ${STATUS} -ne 0 ]]; then _pass "dockerfile_with_root_user_fails"; else _fail "dockerfile_with_root_user_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'FROM python:3.12-slim\nUSER app:app\n' Dockerfile
_unprivileged
if [[ ${STATUS} -eq 0 ]]; then _pass "dockerfile_with_non_root_user_passes"; else _fail "dockerfile_with_non_root_user_passes" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    image: alpine\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_a_docker-compose.yml_helper_sets_user"* ]]; then _pass "compose_foreign_image_without_user_fails"; else _fail "compose_foreign_image_without_user_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    image: alpine\n    user: "10001:10001"\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -eq 0 ]]; then _pass "compose_foreign_image_with_user_passes"; else _fail "compose_foreign_image_with_user_passes" "exit ${STATUS}: ${OUTPUT}"; fi

# the images of this checkout are found by reference first; an absent one is left alone,
# a listing or a removal that fails fails, and nothing is pruned
_image_rm() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_IMAGE_LS="$1" FAKE_RM="$2" bash -c 'source "$1/tests/stack.sh"; stack_image_rm img:1' _ "${ROOT}" 2>&1)
    STATUS=$?
}
_image_rm present ok
if [[ ${STATUS} -eq 0 ]] && grep -q "^image ls --quiet --filter reference=img:1" "${FAKE_DOCKER_LOG}" && grep -q "^image rm img:1" "${FAKE_DOCKER_LOG}" && ! grep -q "prune" "${FAKE_DOCKER_LOG}"; then _pass "image_is_listed_by_reference_then_removed"; else _fail "image_is_listed_by_reference_then_removed" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
_image_rm absent ok
if [[ ${STATUS} -eq 0 ]] && ! grep -q "^image rm" "${FAKE_DOCKER_LOG}"; then _pass "absent_image_is_not_removed"; else _fail "absent_image_is_not_removed" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
_image_rm fail ok
if [[ ${STATUS} -ne 0 ]] && ! grep -q "^image rm" "${FAKE_DOCKER_LOG}"; then _pass "failed_image_listing_fails_and_removes_nothing"; else _fail "failed_image_listing_fails_and_removes_nothing" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
_image_rm present fail
if [[ ${STATUS} -ne 0 ]]; then _pass "failed_image_removal_fails"; else _fail "failed_image_removal_fails" "exit ${STATUS}: ${OUTPUT}"; fi

# an explicit user: decides over the Dockerfile and the image; a later USER decides in a Dockerfile
_fixture a 'FROM python:3.12-slim\nUSER app\nUSER root\n' Dockerfile
_unprivileged
if [[ ${STATUS} -ne 0 ]]; then _pass "dockerfile_with_a_later_root_user_fails"; else _fail "dockerfile_with_a_later_root_user_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'FROM mwaeckerlin/product\nUSER root\n' Dockerfile
_unprivileged
if [[ ${STATUS} -ne 0 ]]; then _pass "product_dockerfile_with_root_user_fails"; else _fail "product_dockerfile_with_root_user_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    build: .\n    user: root\n' docker-compose.yml
printf 'FROM python:3.12-slim\nUSER tester\n' > "${WORK}/fx/a/Dockerfile"
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_a_docker-compose.yml_helper_sets_user"* ]]; then _pass "built_helper_with_user_tester_and_user_root_fails"; else _fail "built_helper_with_user_tester_and_user_root_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    image: alpine\n    user: "0:0"\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_a_docker-compose.yml_helper_sets_user"* ]]; then _pass "foreign_image_with_user_0_0_fails"; else _fail "foreign_image_with_user_0_0_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    image: ${E2E_IMAGE}\n    user: 0\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -ne 0 ]]; then _pass "product_image_with_user_0_fails"; else _fail "product_image_with_user_0_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    build: .\n    user: "10001:10001"\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -eq 0 ]]; then _pass "built_helper_with_user_10001_passes"; else _fail "built_helper_with_user_10001_passes" "exit ${STATUS}: ${OUTPUT}"; fi

# the probe of an interpreter shows its absence only with status 127
for pair in "127:pass" "126:fail" "125:fail" "0:fail"; do
    status="${pair%%:*}"
    FAKE_RUN_STATUS="${status}" _contract image-contract.sh img:1
    if [[ "${pair##*:}" == pass ]]; then
        if [[ "${OUTPUT}" == *"PASS  img:1_no_sh"* && "${OUTPUT}" == *"PASS  img:1_no_perl"* ]]; then _pass "probe_status_${status}_shows_absence"; else _fail "probe_status_${status}_shows_absence" "${OUTPUT: -300}"; fi
    elif [[ "${status}" == 0 ]]; then
        if [[ "${OUTPUT}" == *"FAIL  img:1_no_sh: /bin/sh exists — image is not headless"* ]]; then _pass "probe_status_0_fails_as_not_headless"; else _fail "probe_status_0_fails_as_not_headless" "${OUTPUT: -300}"; fi
    else
        if [[ "${OUTPUT}" == *"FAIL  img:1_no_sh: docker run of /bin/sh ended with status ${status}"* && "${OUTPUT}" == *"FAIL  img:1_no_perl: docker run of /usr/bin/perl ended with status ${status}"* ]]; then _pass "probe_status_${status}_fails_naming_the_status"; else _fail "probe_status_${status}_fails_naming_the_status" "${OUTPUT: -300}"; fi
    fi
done


# the volumes and networks of the project are owner-checked as the containers are: with no
# container listed, a missing, foreign or mixed owner or a failed listing keeps everything
for kind in volume network; do
    var=FAKE_VOLUMES
    [[ "${kind}" == network ]] && var=FAKE_NETWORKS
    for state in unlabelled foreign mixed fail; do
        : > "${FAKE_DOCKER_LOG}"
        OUTPUT=$(env FAKE_PS=empty "${var}=${state}" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" "${STACK}" 2>&1)
        STATUS=$?
        if [[ ${STATUS} -ne 0 ]] && ! grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}" && [[ "${OUTPUT}" == *"another owner or without an owner label"* || "${OUTPUT}" == *"could not be listed"* ]]; then
            _pass "empty_containers_with_${state}_${kind}s_keep_the_stack"
        else
            _fail "empty_containers_with_${state}_${kind}s_keep_the_stack" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
        fi
    done
done
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(env FAKE_PS=empty FAKE_VOLUMES=own FAKE_NETWORKS=own bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" "${STACK}" 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 0 ]] && grep -q "^compose -f x.yml down --volumes --remove-orphans \[project=${STACK}-${OWNER}\]" "${FAKE_DOCKER_LOG}" && grep -q "^volume ls --filter name=${STACK}-${OWNER}_" "${FAKE_DOCKER_LOG}" && grep -q "^network ls --filter label=com.docker.compose.project=${STACK}-${OWNER}" "${FAKE_DOCKER_LOG}"; then _pass "owned_volumes_and_networks_are_removed_with_the_stack"; else _fail "owned_volumes_and_networks_are_removed_with_the_stack" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
for var in FAKE_VOLUMES FAKE_NETWORKS; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env FAKE_PS=empty "${var}=foreign" bash "${ROOT}/tests/${RUNNER}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"another owner or without an owner label"* ]]; then _pass "runner_keeps_a_stack_with_foreign_${var#FAKE_}"; else _fail "runner_keeps_a_stack_with_foreign_${var#FAKE_}" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"; fi
done

# the name query alone: the label query is listed successfully and empty, and only the name
# query (the prefix `<project>_`) names a resource of another owner, without one, mixed or fails
for kind in volume network; do
    var=FAKE_VOLUMES
    [[ "${kind}" == network ]] && var=FAKE_NETWORKS
    for via in name label; do
        for state in unlabelled foreign mixed fail; do
            : > "${FAKE_DOCKER_LOG}"
            OUTPUT=$(env FAKE_PS=empty FAKE_VIA="${via}" "${var}=${state}" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" "${STACK}" 2>&1)
            STATUS=$?
            if [[ ${STATUS} -ne 0 ]] && ! grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}" && [[ "${OUTPUT}" == *"another owner or without an owner label"* || "${OUTPUT}" == *"could not be listed"* ]]; then
                _pass "via_${via}_${state}_${kind}s_keep_the_stack"
            else
                _fail "via_${via}_${state}_${kind}s_keep_the_stack" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
            fi
        done
    done
    # green control: a name that only contains the project name is no resource of the project
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env FAKE_PS=empty FAKE_VIA=name "${var}=substring" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" "${STACK}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -eq 0 ]] && grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}"; then _pass "unrelated_substring_${kind}_name_does_not_block_the_removal"; else _fail "unrelated_substring_${kind}_name_does_not_block_the_removal" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
done

# negative in a copy: without the volume and network check, the same foreign volume is removed with the stack
mkdir -p "${WORK}/idle/tests"
IDLE=$(<"${ROOT}/tests/stack.sh")
LOOP='for kind in volume network; do'
NOLOOP='for kind in; do'
IDLE="${IDLE/"${LOOP}"/"${NOLOOP}"}"
if [[ "${IDLE}" != *"${LOOP}"* ]]; then
    printf '%s\n' "${IDLE}" > "${WORK}/idle/tests/stack.sh"
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env FAKE_PS=empty FAKE_VOLUMES=foreign bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${WORK}/idle" "${STACK}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -eq 0 ]] && grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}"; then _pass "mutant_without_the_volume_and_network_check_removes_the_foreign_volume"; else _fail "mutant_without_the_volume_and_network_check_removes_the_foreign_volume" "exit ${STATUS}: ${OUTPUT}"; fi
else
    _fail "mutant_of_the_volume_check_was_built" "the loop of stack_owned has another form"
fi


# the containers of the contract: started with labels, named by their id afterwards, removed by that id
ZEROS=0000000000000000000000000000000000000000000000000000000000000000
OWNER_HASH="$(printf '%s' "${ROOT}" | sha256sum | cut -c1-8)"
FAKE_EXEC_OUT=proxy_read_timeout FAKE_RUN_D=fail _contract config-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"the container could not be started"* ]] && ! grep -q -E '^(exec|logs|rm|stop) ' "${FAKE_DOCKER_LOG}"; then _pass "failed_start_fails_the_contract_and_names_no_container"; else _fail "failed_start_fails_the_contract_and_names_no_container" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_EXEC_OUT=proxy_read_timeout FAKE_RUN_D=none _contract config-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"the container could not be started"* ]] && ! grep -q -E '^(exec|logs|rm|stop) ' "${FAKE_DOCKER_LOG}"; then _pass "output_without_an_id_fails_the_contract_and_names_no_container"; else _fail "output_without_an_id_fails_the_contract_and_names_no_container" "exit ${STATUS}: ${OUTPUT: -300}"; fi
FAKE_EXEC_OUT=proxy_read_timeout FAKE_RUN_D=ok _contract config-contract.sh img:1
if grep -q "^run -d --pull=never --label claude.machine-run=${PACTA_LOCK_HOLDER_MACHINE:-} --label reverse-proxy.e2e-owner=${OWNER_HASH} " "${FAKE_DOCKER_LOG}" && grep -q "^exec ${ZEROS} " "${FAKE_DOCKER_LOG}" && grep -q "^logs ${ZEROS}" "${FAKE_DOCKER_LOG}" && grep -q "^rm -f ${ZEROS}" "${FAKE_DOCKER_LOG}"; then _pass "started_containers_carry_both_labels_and_are_named_and_removed_by_their_id"; else _fail "started_containers_carry_both_labels_and_are_named_and_removed_by_their_id" "$(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_EXEC_OUT=proxy_read_timeout FAKE_RUN_D=ok FAKE_CONTAINER_RM=fail _contract config-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"container ${ZEROS} could not be removed"* ]]; then _pass "failed_container_removal_fails_the_contract"; else _fail "failed_container_removal_fails_the_contract" "exit ${STATUS}: ${OUTPUT: -300}"; fi
# an interrupt in the middle of the first container removes it by its id and keeps the status of the interrupt
: > "${FAKE_DOCKER_LOG}"
FAKE_EXEC_OUT=proxy_read_timeout FAKE_RUN_D=ok FAKE_EXEC_SLEEP=5 timeout --preserve-status --signal=TERM 2 bash "${ROOT}/tests/config-contract.sh" img:1 > "${WORK}/interrupted.out" 2>&1
STATUS=$?
if [[ ${STATUS} -eq 143 ]] && grep -q "^rm -f ${ZEROS}" "${FAKE_DOCKER_LOG}"; then _pass "interrupt_removes_the_started_container_by_its_id"; else _fail "interrupt_removes_the_started_container_by_its_id" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
mkdir -p "${WORK}/leaky/tests"
LEAKY=$(<"${ROOT}/tests/config-contract.sh")
TRAP='trap finish EXIT'
NOTRAP='trap : EXIT'
LEAKY="${LEAKY/"${TRAP}"/"${NOTRAP}"}"
if [[ "${LEAKY}" == *"${NOTRAP}"* ]]; then
    printf '%s\n' "${LEAKY}" > "${WORK}/leaky/tests/config-contract.sh"
    : > "${FAKE_DOCKER_LOG}"
    FAKE_EXEC_OUT=proxy_read_timeout FAKE_RUN_D=ok FAKE_EXEC_SLEEP=5 timeout --preserve-status --signal=TERM 2 bash "${WORK}/leaky/tests/config-contract.sh" img:1 > "${WORK}/leaky.out" 2>&1
    if ! grep -q "^rm -f ${ZEROS}" "${FAKE_DOCKER_LOG}"; then _pass "mutant_without_the_exit_cleanup_leaves_the_container_behind"; else _fail "mutant_without_the_exit_cleanup_leaves_the_container_behind" "$(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_exit_cleanup_was_built" "the trap of tests/config-contract.sh has another form"
fi

# the other runners take a lock of their own, keep a stack they cannot list or that holds a resource of another
# owner, and stop before they build when the removal at the start fails
for entry in "run-https-e2e.sh@@reverse-proxy-https-e2e" "run-oidc-e2e.sh@@reverse-proxy-oidc-e2e"; do
    runner="${entry%%@@*}"
    rest="${entry#*@@}"
    stack="${rest%%@@*}"
    arguments="${rest#*@@}"
    [[ "${arguments}" == "${rest}" ]] && arguments=""
    for listing in fail foreign unlabelled mixed; do
        : > "${FAKE_DOCKER_LOG}"
        OUTPUT=$(FAKE_PS="${listing}" bash "${ROOT}/tests/${runner}" ${arguments} 2>&1)
        STATUS=$?
        if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"could not be listed"* || "${OUTPUT}" == *"another owner or without an owner label"* ]]; then
            _pass "${runner%.sh}${arguments:+_${arguments}}_keeps_the_stack_on_a_${listing}_listing"
        else
            _fail "${runner%.sh}${arguments:+_${arguments}}_keeps_the_stack_on_a_${listing}_listing" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
        fi
    done
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS=own FAKE_DOWN=fail bash "${ROOT}/tests/${runner}" ${arguments} 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 ]] && ! grep -q -E '^(compose .* )?(up|run|build|exec|tag|save|image)( |$)' "${FAKE_DOCKER_LOG}" && [[ "${OUTPUT}" == *"failed, so it may still stand"* ]]; then
        _pass "${runner%.sh}${arguments:+_${arguments}}_does_not_start_after_a_failed_removal"
    else
        _fail "${runner%.sh}${arguments:+_${arguments}}_does_not_start_after_a_failed_removal" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
    mkdir -p "${E2E_LOCK_DIR}"
    exec 8> "${E2E_LOCK_DIR}/e2e-${stack}.lock"
    flock -n 8
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS=own bash "${ROOT}/tests/${runner}" ${arguments} 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 ]] && [[ ! -s "${FAKE_DOCKER_LOG}" ]] && [[ "${OUTPUT}" == *"another command of the stack ${stack}"* ]]; then
        _pass "${runner%.sh}${arguments:+_${arguments}}_changes_nothing_while_the_lock_is_held"
    else
        _fail "${runner%.sh}${arguments:+_${arguments}}_changes_nothing_while_the_lock_is_held" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
    exec 8>&-
done

# a release lookup on a file that does not exist, or with a tag that names no version, stops tests/run-oidc-e2e.sh
# before any docker call and names the address it asked
printf '[{"tag_name": "version/latest", "draft": false, "prerelease": false}]\n' > "${WORK}/authentik-release-no-version.json"
for entry in "a_missing_file:${WORK}/authentik-release-missing.json" "no_version:${WORK}/authentik-release-no-version.json"; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env AUTHENTIK_RELEASES="file://${entry#*:}" timeout "${LIMIT}" bash "${ROOT}/tests/run-oidc-e2e.sh" 2>&1)
    STATUS=$?
    name="run-oidc-e2e_release_lookup_with_${entry%%:*}_stops_before_docker"
    if [[ ${STATUS} -ne 0 && ! -s "${FAKE_DOCKER_LOG}" && "${OUTPUT}" == *"file://${entry#*:}"* ]]; then
        _pass "${name}"
    else
        _fail "${name}" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done
# a green run names the release it read, looks its image up on ghcr before the build, and builds with it
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(env FAKE_PS=own timeout "${LIMIT}" bash "${ROOT}/tests/run-oidc-e2e.sh" 2>&1)
STATUS=$?
MANIFEST_LINE=$(grep -n -m 1 -F "manifest inspect ghcr.io/goauthentik/server:2026.8.7 " "${FAKE_DOCKER_LOG}" | cut -d: -f1)
BUILD_LINE=$(grep -n -m 1 -E "^compose .* build " "${FAKE_DOCKER_LOG}" | cut -d: -f1)
if [[ ${STATUS} -eq 0 && "${OUTPUT}" == *"==> Authentik 2026.8.7, the newest release"* && -n "${MANIFEST_LINE}" && -n "${BUILD_LINE}" \
    && ${MANIFEST_LINE} -lt ${BUILD_LINE} && $(grep -c -E "^manifest " "${FAKE_DOCKER_LOG}") -eq 1 \
    && $(grep -c -x "env of the build: AUTHENTIK_VERSION=2026.8.7" "${FAKE_DOCKER_LOG}") -ge 1 \
    && $(grep -c "^env of the build: " "${FAKE_DOCKER_LOG}") -eq $(grep -c -x "env of the build: AUTHENTIK_VERSION=2026.8.7" "${FAKE_DOCKER_LOG}") ]]; then
    _pass "run-oidc-e2e_green_run_builds_the_newest_authentik_release_after_its_image_was_found"
else
    _fail "run-oidc-e2e_green_run_builds_the_newest_authentik_release_after_its_image_was_found" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi
# a release whose image ghcr does not hold yet, or a lookup that fails, stops the run before the build
for entry in "missing:release 2026.8.7 has no image on ghcr yet" "fail:could not be looked up on ghcr: Get"; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env FAKE_PS=own FAKE_MANIFEST="${entry%%:*}" timeout "${LIMIT}" bash "${ROOT}/tests/run-oidc-e2e.sh" 2>&1)
    STATUS=$?
    name="run-oidc-e2e_FAKE_MANIFEST_${entry%%:*}_stops_before_the_build"
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"${entry#*:}"* ]] && grep -q -E "^manifest inspect " "${FAKE_DOCKER_LOG}" \
        && ! grep -q -E "^compose .* (build|up|run) " "${FAKE_DOCKER_LOG}"; then
        _pass "${name}"
    else
        _fail "${name}" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done
# tests/authentik-release.py against a server on 127.0.0.1 that records the headers it receives (tests/authentik-release-test.py)
if CASES=$(timeout "${LIMIT}" python3 "${ROOT}/tests/authentik-release-test.py" --list 2>&1) && [[ -n "${CASES}" ]]; then
    for case in ${CASES}; do
        if OUTPUT=$(timeout "${LIMIT}" python3 "${ROOT}/tests/authentik-release-test.py" "${case}" 2>&1); then
            _pass "authentik-release_${case}"
        else
            _fail "authentik-release_${case}" "${OUTPUT: -300}"
        fi
    done
else
    _fail "authentik-release_cases_are_listed" "${CASES: -300}"
fi

# the wrapper removes its private tags on every way out: a signal while the build or the contract still
# runs in the foreground ends it with 143 and leaves no tag, also when the lookup or the removal fails;
# a copy without the exit trap leaves the tags behind
for phase in build contract; do
    for failure in none rm ls; do
        : > "${FAKE_DOCKER_LOG}"
        sleeper=FAKE_RUN_SLEEP=5
        [[ "${phase}" == build ]] && sleeper=FAKE_BUILD_SLEEP=5
        injected=FAKE_UNUSED=1
        [[ "${failure}" == rm ]] && injected=FAKE_RM=fail
        [[ "${failure}" == ls ]] && injected=FAKE_IMAGE_LS=fail
        env "${sleeper}" "${injected}" timeout --preserve-status --signal=TERM 2 bash "${ROOT}/tests/image-check.sh" image > "${WORK}/interrupted.out" 2>&1
        STATUS=$?
        lookup="^image ls --quiet --filter reference=.*-test:"
        removal="^image rm .*-test:"
        if [[ ${STATUS} -eq 143 ]] && grep -q -E "${lookup}" "${FAKE_DOCKER_LOG}" && { [[ "${failure}" != none ]] || grep -q -E "${removal}" "${FAKE_DOCKER_LOG}"; }; then
            _pass "signal_during_the_${phase}_removes_the_tags_and_keeps_143_with_failing_${failure}"
        else
            _fail "signal_during_the_${phase}_removes_the_tags_and_keeps_143_with_failing_${failure}" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"
        fi
    done
done
mkdir -p "${WORK}/leakywrapper/tests"
LEAKY=$(<"${ROOT}/tests/image-check.sh")
TRAP='trap finish EXIT'
NOTRAP='trap : EXIT'
LEAKY="${LEAKY/"${TRAP}"/"${NOTRAP}"}"
if [[ "${LEAKY}" == *"${NOTRAP}"* ]]; then
    cp "${ROOT}/tests/stack.sh" "${WORK}/leakywrapper/tests/stack.sh"
    mkdir -p "${WORK}/leakywrapper/tests/e2e"
    cp "${ROOT}/tests/e2e/docker-compose.yml" "${WORK}/leakywrapper/tests/e2e/docker-compose.yml"
    printf '%s\n' "${LEAKY}" > "${WORK}/leakywrapper/tests/image-check.sh"
    : > "${FAKE_DOCKER_LOG}"
    env FAKE_BUILD_SLEEP=5 timeout --preserve-status --signal=TERM 2 bash "${WORK}/leakywrapper/tests/image-check.sh" image > "${WORK}/leaky.out" 2>&1
    if ! grep -q -E "^image rm .*-test:" "${FAKE_DOCKER_LOG}"; then _pass "mutant_wrapper_without_the_exit_trap_leaves_the_tags_behind"; else _fail "mutant_wrapper_without_the_exit_trap_leaves_the_tags_behind" "$(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_wrapper_trap_was_built" "the trap of tests/image-check.sh has another form"
fi

# a second TERM while the removal of the tag runs does not end the wrapper: the removal is finished, the lock stays
# held until then and is free after, and the status is that of the first signal; a copy that resets INT and TERM
# before the cleanup is ended by the second signal
_twice() {
    : > "${FAKE_DOCKER_LOG}"
    env FAKE_BUILD_SLEEP=2 FAKE_RM_SLEEP=4 timeout --preserve-status --signal=TERM 3 timeout --foreground --preserve-status --signal=TERM 1 bash "${ROOT}/tests/image-check.sh" image > "${WORK}/twice.out" 2>&1 &
    local outer=$!
    for _ in $(seq 1 100); do grep -q "^image rm " "${FAKE_DOCKER_LOG}" && break; sleep 0.1; done
    sleep 1.5
    if flock -n "${E2E_LOCK_DIR}/e2e-${STACK}.lock" true; then DURING=free; else DURING=held; fi
    wait "${outer}"
    STATUS=$?
    echo "wrapper ended" >> "${FAKE_DOCKER_LOG}"
    if flock -n "${E2E_LOCK_DIR}/e2e-${STACK}.lock" true; then AFTER=free; else AFTER=held; fi
    if grep -q "^removal finished" "${FAKE_DOCKER_LOG}"; then FINISHED=yes; else FINISHED=no; fi
    FIN_LINE=$(grep -n "^removal finished" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    END_LINE=$(grep -n "^wrapper ended" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
}
_twice
if [[ "${DURING}" == held && "${AFTER}" == free && "${FINISHED}" == yes && ${STATUS} -eq 143 && -n "${FIN_LINE}" && -n "${END_LINE}" && ${FIN_LINE} -lt ${END_LINE} ]]; then _pass "second_term_during_the_removal_does_not_end_the_wrapper_and_the_lock_stays_held"; else _fail "second_term_during_the_removal_does_not_end_the_wrapper_and_the_lock_stays_held" "during ${DURING}, after ${AFTER}, removal finished ${FINISHED}, exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
mkdir -p "${WORK}/twicewrapper"
mkdir -p "${WORK}/twicewrapper/tests/e2e"
cp "${ROOT}/tests/stack.sh" "${WORK}/twicewrapper/tests/stack.sh"
cp "${ROOT}/tests/e2e/docker-compose.yml" "${WORK}/twicewrapper/tests/e2e/docker-compose.yml"
OLDTRAP="trap '' INT TERM"
NEWTRAP="trap - INT TERM"
TWICE=$(<"${ROOT}/tests/image-check.sh")
TWICE="${TWICE/"${OLDTRAP}"/"${NEWTRAP}"}"
if [[ "${TWICE}" == *"${NEWTRAP}"* && "${TWICE}" != *"${OLDTRAP}"* ]]; then
    printf '%s\n' "${TWICE}" > "${WORK}/twicewrapper/tests/image-check.sh"
    _twice_mutant() { :; }
    : > "${FAKE_DOCKER_LOG}"
    env FAKE_BUILD_SLEEP=2 FAKE_RM_SLEEP=4 timeout --preserve-status --signal=TERM 3 timeout --foreground --preserve-status --signal=TERM 1 bash "${WORK}/twicewrapper/tests/image-check.sh" image > "${WORK}/twice-mutant.out" 2>&1
    echo "wrapper ended" >> "${FAKE_DOCKER_LOG}"
    # the orphaned removal ends later; the wrapper itself must have ended before it
    sleep 3.5
    FIN_LINE=$(grep -n "^removal finished" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    END_LINE=$(grep -n "^wrapper ended" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    if [[ -n "${END_LINE}" && ( -z "${FIN_LINE}" || ${END_LINE} -lt ${FIN_LINE} ) ]]; then _pass "mutant_that_resets_int_and_term_before_the_cleanup_is_ended_by_the_second_signal"; else _fail "mutant_that_resets_int_and_term_before_the_cleanup_is_ended_by_the_second_signal" "$(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_signal_reset_was_built" "the reset of the wrapper has another form"
fi

# a second INT while the removal of the tag runs does not end the wrapper: the removal is finished, the lock stays
# held until then and is free after, and the status is that of the first signal; a copy that resets only INT
# before the cleanup is ended by the second signal
_twiceint() {
    : > "${FAKE_DOCKER_LOG}"
    env FAKE_BUILD_SLEEP=2 FAKE_RM_SLEEP=4 timeout --preserve-status --signal=INT 3 timeout --foreground --preserve-status --signal=TERM 1 bash "${ROOT}/tests/image-check.sh" image > "${WORK}/twiceint.out" 2>&1 &
    local outer=$!
    for _ in $(seq 1 100); do grep -q "^image rm " "${FAKE_DOCKER_LOG}" && break; sleep 0.1; done
    sleep 1.5
    if flock -n "${E2E_LOCK_DIR}/e2e-${STACK}.lock" true; then DURING=free; else DURING=held; fi
    wait "${outer}"
    STATUS=$?
    echo "wrapper ended" >> "${FAKE_DOCKER_LOG}"
    if flock -n "${E2E_LOCK_DIR}/e2e-${STACK}.lock" true; then AFTER=free; else AFTER=held; fi
    if grep -q "^removal finished" "${FAKE_DOCKER_LOG}"; then FINISHED=yes; else FINISHED=no; fi
    FIN_LINE=$(grep -n "^removal finished" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    END_LINE=$(grep -n "^wrapper ended" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
}
_twiceint
if [[ "${DURING}" == held && "${AFTER}" == free && "${FINISHED}" == yes && ${STATUS} -eq 143 && -n "${FIN_LINE}" && -n "${END_LINE}" && ${FIN_LINE} -lt ${END_LINE} ]]; then _pass "second_int_during_the_removal_does_not_end_the_wrapper_and_the_lock_stays_held"; else _fail "second_int_during_the_removal_does_not_end_the_wrapper_and_the_lock_stays_held" "during ${DURING}, after ${AFTER}, removal finished ${FINISHED}, exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
mkdir -p "${WORK}/twiceintwrapper"
mkdir -p "${WORK}/twiceintwrapper/tests/e2e"
cp "${ROOT}/tests/stack.sh" "${WORK}/twiceintwrapper/tests/stack.sh"
cp "${ROOT}/tests/e2e/docker-compose.yml" "${WORK}/twiceintwrapper/tests/e2e/docker-compose.yml"
OLDTRAP="trap '' INT TERM"
NEWTRAP="trap - INT"$'\n'"    trap '' TERM"
TWICE=$(<"${ROOT}/tests/image-check.sh")
TWICE="${TWICE/"${OLDTRAP}"/"${NEWTRAP}"}"
if [[ "${TWICE}" == *"${NEWTRAP}"* && "${TWICE}" != *"${OLDTRAP}"* ]]; then
    printf '%s\n' "${TWICE}" > "${WORK}/twiceintwrapper/tests/image-check.sh"
    _twiceint_mutant() { :; }
    : > "${FAKE_DOCKER_LOG}"
    env FAKE_BUILD_SLEEP=2 FAKE_RM_SLEEP=4 timeout --preserve-status --signal=INT 3 timeout --foreground --preserve-status --signal=TERM 1 bash "${WORK}/twiceintwrapper/tests/image-check.sh" image > "${WORK}/twiceint-mutant.out" 2>&1
    echo "wrapper ended" >> "${FAKE_DOCKER_LOG}"
    # the orphaned removal ends later; the wrapper itself must have ended before it
    sleep 3.5
    FIN_LINE=$(grep -n "^removal finished" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    END_LINE=$(grep -n "^wrapper ended" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
    if [[ -n "${END_LINE}" && ( -z "${FIN_LINE}" || ${END_LINE} -lt ${FIN_LINE} ) ]]; then _pass "mutant_that_resets_only_int_before_the_cleanup_is_ended_by_the_second_int"; else _fail "mutant_that_resets_only_int_before_the_cleanup_is_ended_by_the_second_int" "$(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_int_reset_was_built" "the reset of the wrapper has another form"
fi

# the normal cleanup of the runner, which the EXIT trap starts after a signal, holds the lock and ignores a second INT or
# TERM: the first TERM ends the runner during its build, the second signal arrives while the removal of its image runs;
# the removal is finished before the runner ends, the lock is held until then and free after, and the status is that
# of the first signal; a copy with the old stack_finish is ended by the second signal
_finish_signals() {
    : > "${FAKE_DOCKER_LOG}"
    # a plain `&` starts the job with SIGINT ignored, so the second INT would reach nothing: job control starts it as a terminal does
    set -m
    env FAKE_PS=empty FAKE_BUILD_SLEEP=2 FAKE_RM_SLEEP=4 timeout --preserve-status --signal="$1" 3 timeout --foreground --preserve-status --signal=TERM 1 bash "$2/tests/${RUNNER}" > "${WORK}/finish-$1.out" 2>&1 &
    local outer=$!
    set +m
    for _ in $(seq 1 100); do grep -q "^image rm " "${FAKE_DOCKER_LOG}" && break; sleep 0.1; done
    sleep 1.5
    if flock -n "${E2E_LOCK_DIR}/e2e-reverse-proxy-e2e.lock" true; then DURING=free; else DURING=held; fi
    wait "${outer}"
    STATUS=$?
    echo "runner ended" >> "${FAKE_DOCKER_LOG}"
    if flock -n "${E2E_LOCK_DIR}/e2e-reverse-proxy-e2e.lock" true; then AFTER=free; else AFTER=held; fi
    # the orphaned removal of a runner that was ended early finishes later
    sleep "$3"
    REMOVALS=$(grep -c "^image rm " "${FAKE_DOCKER_LOG}")
    FINISHED=$(grep -c "^removal finished" "${FAKE_DOCKER_LOG}")
    FIN_LINE=$(grep -n "^removal finished" "${FAKE_DOCKER_LOG}" | tail -n 1 | cut -d: -f1)
    END_LINE=$(grep -n "^runner ended" "${FAKE_DOCKER_LOG}" | head -n 1 | cut -d: -f1)
}
# the copy of the checkout with the old stack_finish: the other entries are links, tests/ is a copy
FINISHROOT="${WORK}/finishroot"
mkdir -p "${FINISHROOT}"
for entry in "${ROOT}"/* "${ROOT}"/.[!.]*; do
    [[ -e "${entry}" ]] || continue
    case "${entry##*/}" in tests | build | node_modules | .git) continue ;; esac
    ln -s "${entry}" "${FINISHROOT}/${entry##*/}"
done
cp -r "${ROOT}/tests" "${FINISHROOT}/tests"
OLDFINISH=$(<"${FINISHROOT}/tests/stack.sh")
IGNORING="    trap '' INT TERM"$'\n'
NOTIGNORING=""
OLDFINISH="${OLDFINISH/"${IGNORING}"/"${NOTIGNORING}"}"
FINISH_MUTANT=1
if [[ "${OLDFINISH}" == *"trap '' INT TERM"* ]]; then
    FINISH_MUTANT=0
    _fail "mutant_of_stack_finish_was_built" "stack_finish has another form"
else
    printf '%s\n' "${OLDFINISH}" > "${FINISHROOT}/tests/stack.sh"
fi
for sig in INT TERM; do
    _finish_signals "${sig}" "${ROOT}" 0
    if [[ "${DURING}" == held && "${AFTER}" == free && ${STATUS} -eq 143 && ${REMOVALS} -ge 1 && ${FINISHED} -eq ${REMOVALS} && -n "${FIN_LINE}" && -n "${END_LINE}" && ${FIN_LINE} -lt ${END_LINE} ]]; then
        _pass "second_${sig}_during_the_runner_cleanup_does_not_end_it_and_the_lock_stays_held"
    else
        _fail "second_${sig}_during_the_runner_cleanup_does_not_end_it_and_the_lock_stays_held" "during ${DURING}, after ${AFTER}, exit ${STATUS}, removals ${REMOVALS}, finished ${FINISHED}: $(cat "${FAKE_DOCKER_LOG}")"
    fi
    if [[ ${FINISH_MUTANT} -eq 1 ]]; then
        _finish_signals "${sig}" "${FINISHROOT}" 3.5
        if [[ -n "${END_LINE}" && ( -z "${FIN_LINE}" || ${END_LINE} -lt ${FIN_LINE} ) ]]; then
            _pass "mutant_with_the_old_stack_finish_is_ended_by_a_second_${sig}"
        else
            _fail "mutant_with_the_old_stack_finish_is_ended_by_a_second_${sig}" "$(cat "${FAKE_DOCKER_LOG}")"
        fi
    fi
done

# a measurement that fails counts: a directory that does not exist, a failed search, an unreadable file and a directory
# without any Dockerfile and any compose file fail the gate
OUTPUT=$(bash "${ROOT}/tests/unprivileged-contract.sh" "${WORK}/no-such-directory" 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 2 && "${OUTPUT}" == *"is not a directory"* && "${OUTPUT}" != *"0 passed, 0 failed"* ]]; then _pass "missing_directory_fails_the_gate_with_status_2"; else _fail "missing_directory_fails_the_gate_with_status_2" "exit ${STATUS}: ${OUTPUT}"; fi
rm -rf "${WORK}/fx" && mkdir -p "${WORK}/fx/empty"
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  directory_holds_a_dockerfile_or_a_compose_file"* ]]; then _pass "empty_directory_fails_the_gate"; else _fail "empty_directory_fails_the_gate" "exit ${STATUS}: ${OUTPUT}"; fi
mkdir -p "${WORK}/findbin"
printf '#!/usr/bin/env bash\nexit 1\n' > "${WORK}/findbin/find"
chmod +x "${WORK}/findbin/find"
_fixture a 'FROM python:3.12-slim\nUSER app\n' Dockerfile
OUTPUT=$(PATH="${WORK}/findbin:${PATH}" bash "${ROOT}/tests/unprivileged-contract.sh" "${WORK}/fx" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  scan_of_dockerfile_files"* && "${OUTPUT}" == *"FAIL  scan_of_compose_files"* ]]; then _pass "failed_search_fails_the_gate"; else _fail "failed_search_fails_the_gate" "exit ${STATUS}: ${OUTPUT}"; fi
# a file that cannot be read cannot be made unreadable for root, so the two cases need another user
if [[ "$(id -u)" -ne 0 ]]; then
    _fixture a 'FROM python:3.12-slim\nUSER app\n' Dockerfile
    chmod 000 "${WORK}/fx/a/Dockerfile"
    _unprivileged
    chmod 600 "${WORK}/fx/a/Dockerfile"
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  dockerfile_a_Dockerfile_is_read"* ]]; then _pass "unreadable_dockerfile_fails_the_gate"; else _fail "unreadable_dockerfile_fails_the_gate" "exit ${STATUS}: ${OUTPUT}"; fi
    _fixture a 'services:\n  helper:\n    image: alpine\n    user: "10001:10001"\n' docker-compose.yml
    chmod 000 "${WORK}/fx/a/docker-compose.yml"
    _unprivileged
    chmod 600 "${WORK}/fx/a/docker-compose.yml"
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_a_docker-compose.yml_is_read"* ]]; then _pass "unreadable_compose_file_fails_the_gate"; else _fail "unreadable_compose_file_fails_the_gate" "exit ${STATUS}: ${OUTPUT}"; fi
fi

# a service that runs as root needs the decision it rests on: a reason in a comment is no authorization
_fixture a 'services:\n  helper:\n    # root-required: chown of a volume\n    image: alpine\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  compose_a_docker-compose.yml_helper_root_exception_has_a_decision"* ]]; then _pass "root_exception_without_a_decision_fails"; else _fail "root_exception_without_a_decision_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    # root-required: chown of a volume (decision: 2026-12-01 recorded in the prompt log)\n    image: alpine\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -eq 0 && "${OUTPUT}" == *"PASS  compose_a_docker-compose.yml_helper_documented_root_exception_(chown of a volume; decision 2026-12-01 recorded in the prompt log)"* ]]; then _pass "root_exception_with_a_decision_passes_and_names_it"; else _fail "root_exception_with_a_decision_passes_and_names_it" "exit ${STATUS}: ${OUTPUT}"; fi
_fixture a 'services:\n  helper:\n    # root-required: chown of a volume (decision: yesterday)\n    image: alpine\n' docker-compose.yml
_unprivileged
if [[ ${STATUS} -ne 0 ]]; then _pass "root_exception_with_an_undated_decision_fails"; else _fail "root_exception_with_an_undated_decision_fails" "exit ${STATUS}: ${OUTPUT}"; fi

_reset_fake() { rm -f "${FAKE_DOCKER_LOG}.ids" "${FAKE_DOCKER_LOG}.pending" "${FAKE_DOCKER_LOG}.rmfailed" "${FAKE_DOCKER_LOG}.built"; }
NINE="$(printf '%064d' 9)"
ONE="$(printf '%064d' 1)"

# the configuration counts only from an `nginx -T` that succeeded and a log that was read; a plausible text of a failed call
# does not satisfy a case
FAKE_EXEC_OUT='proxy_read_timeout 86400; worker_connections 1024;' FAKE_EXEC_STATUS=1 CONFIG_ATTEMPTS=2 CONFIG_PAUSE=0 FAKE_RUN_D=ok _contract config-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"did not succeed with the rendered configuration in 2 attempts"* && "${OUTPUT}" == *"FAIL  settings_default"* && "${OUTPUT}" != *"PASS  settings_default"* ]]; then _pass "failed_nginx_dump_does_not_satisfy_a_case_and_is_recorded"; else _fail "failed_nginx_dump_does_not_satisfy_a_case_and_is_recorded" "exit ${STATUS}: ${OUTPUT: -500}"; fi
FAKE_EXEC_OUT=proxy_read_timeout FAKE_LOGS=fail FAKE_RUN_D=ok _contract config-contract.sh img:1
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"the log of the container ${ZEROS} could not be read"* && "${OUTPUT}" == *"FAIL  settings_default"* ]]; then _pass "unreadable_log_is_recorded_and_the_case_does_not_pass"; else _fail "unreadable_log_is_recorded_and_the_case_does_not_pass" "exit ${STATUS}: ${OUTPUT: -500}"; fi
# a container the daemon created whose answer never arrived is found again by the label of this invocation
FAKE_EXEC_OUT=proxy_read_timeout FAKE_RUN_D=partial _contract config-contract.sh img:1
if [[ ${STATUS} -ne 0 ]] && grep -q -E "^ps -a --quiet --no-trunc --filter label=reverse-proxy.invocation=[^ ]+ --filter label=reverse-proxy.e2e-owner=${OWNER_HASH}" "${FAKE_DOCKER_LOG}" && grep -q "^rm -f ${NINE}" "${FAKE_DOCKER_LOG}"; then _pass "partial_start_is_found_by_the_label_of_the_invocation_and_removed"; else _fail "partial_start_is_found_by_the_label_of_the_invocation_and_removed" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
# the first removal fails, later containers follow: the id of the first stays recorded and the last call removes it again
FAKE_IDS=distinct FAKE_CONTAINER_RM=first FAKE_EXEC_OUT=proxy_read_timeout FAKE_RUN_D=ok _contract config-contract.sh img:1
if [[ ${STATUS} -ne 0 && "$(grep -c "^rm -f ${ZEROS}" "${FAKE_DOCKER_LOG}")" -eq 2 && "$(grep -c "^rm -f ${ONE}" "${FAKE_DOCKER_LOG}")" -eq 1 ]]; then _pass "failed_first_removal_is_kept_beside_later_containers_and_retried"; else _fail "failed_first_removal_is_kept_beside_later_containers_and_retried" "exit ${STATUS}: first removed $(grep -c "^rm -f ${ZEROS}" "${FAKE_DOCKER_LOG}") times, second $(grep -c "^rm -f ${ONE}" "${FAKE_DOCKER_LOG}") times"; fi

echo ""
echo "==> Ownership contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
