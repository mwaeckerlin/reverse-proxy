# Sourced by the runners of tests/: the compose stack of a runner belongs to
# the checkout. Its project name carries the hash of the path of the checkout,
# each of its containers carries that hash as the label reverse-proxy.e2e-owner and
# the run of the machine queue as claude.machine-run, one command of a stack runs
# at a time under its flock in build/, and a stack is removed only after its
# containers were listed and all carry this checkout; a listing that fails keeps
# the stack.

STACK_ROOT="$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")"
E2E_OWNER="$(printf '%s' "${STACK_ROOT}" | sha256sum | cut -c1-8)"
export E2E_OWNER

# stack_use <name>: the project of the stack <name> of this checkout, under its lock
stack_use() {
    export COMPOSE_PROJECT_NAME="$1-${E2E_OWNER}"
    STACK_NAME="$1"
    local lock="${E2E_LOCK_DIR:-${STACK_ROOT}/build}/e2e-$1.lock"
    mkdir -p "$(dirname "${lock}")"
    exec 9> "${lock}"
    if ! flock -n 9; then
        echo "FAIL  another command of the stack $1 of this checkout runs"
        exit 1
    fi
}

# stack_owned: the stack is empty or this checkout's. The containers, the volumes and
# the networks of the project were listed, and every one of them carries this
# checkout's owner label; a resource without the label, with another one, or a
# listing that fails keeps everything. Volumes and networks are found by the
# project label of Compose and by the name prefix `<project>_`.
stack_owned() {
    local listing id name owner kind filter
    if ! listing=$(docker ps -a --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --format '{{.ID}} {{.Label "reverse-proxy.e2e-owner"}}'); then
        echo "the containers of the stack ${COMPOSE_PROJECT_NAME} could not be listed, so the stack stays" >&2
        return 1
    fi
    while read -r id owner; do
        [[ -z "${id}" ]] && continue
        if [[ "${owner}" != "${E2E_OWNER}" ]]; then
            echo "the stack ${COMPOSE_PROJECT_NAME} holds the container ${id} of another owner or without an owner label and stays" >&2
            return 1
        fi
    done <<< "${listing}"
    for kind in volume network; do
        for filter in "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" "name=${COMPOSE_PROJECT_NAME}_"; do
            if ! listing=$(docker "${kind}" ls --filter "${filter}" --format '{{.Name}} {{.Label "reverse-proxy.e2e-owner"}}'); then
                echo "the ${kind}s of the stack ${COMPOSE_PROJECT_NAME} could not be listed, so the stack stays" >&2
                return 1
            fi
            while read -r name owner; do
                [[ -z "${name}" ]] && continue
                # the name filter matches inside a name; only the prefix belongs to this project
                [[ "${filter}" == name=* && "${name}" != "${COMPOSE_PROJECT_NAME}_"* ]] && continue
                if [[ "${owner}" != "${E2E_OWNER}" ]]; then
                    echo "the stack ${COMPOSE_PROJECT_NAME} holds the ${kind} ${name} of another owner or without an owner label and stays" >&2
                    return 1
                fi
            done <<< "${listing}"
        done
    done
}

# stack_down: removes the stack of COMPOSE with its volumes, when it is this checkout's,
# with the arguments of STACK_DOWN_ARGS added; a failing `compose down` fails the function
stack_down() {
    stack_owned || return 1
    if ! "${COMPOSE[@]}" down --volumes --remove-orphans ${STACK_DOWN_ARGS[@]+"${STACK_DOWN_ARGS[@]}"}; then
        echo "removing the stack ${COMPOSE_PROJECT_NAME} failed, so it may still stand" >&2
        return 1
    fi
}

# stack_image_rm <image>...: removes the images of this checkout that exist, found
# by `docker image ls --filter reference=`; a listing or a removal that fails fails the function
stack_image_rm() {
    local image listing status=0
    for image in "$@"; do
        if ! listing=$(docker image ls --quiet --filter "reference=${image}"); then
            echo "the image ${image} could not be listed, so it stays" >&2
            status=1
            continue
        fi
        [[ -z "${listing}" ]] && continue
        docker image rm "${image}" > /dev/null || status=1
    done
    return "${status}"
}

# stack_finish: the EXIT trap of a runner; it calls the function named in
# STACK_CLEANUP, keeps the status of the work, and turns a green run red when
# that final cleanup fails; a signal that arrives meanwhile is ignored, so the cleanup ends
# before the lock is released
stack_finish() {
    local status=$?
    # the cleanup holds the lock of the stack: a second INT or TERM must not end it, so both are ignored until it is done
    trap '' INT TERM
    trap - EXIT
    if ! "${STACK_CLEANUP}"; then
        echo "the final cleanup failed" >&2
        [[ ${status} -eq 0 ]] && status=1
    fi
    exit "${status}"
}
