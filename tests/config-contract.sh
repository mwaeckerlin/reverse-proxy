#!/usr/bin/env bash
# Config contract: the nginx settings an operator may change are environment
# variables with defaults. `nginx -T` in the running container prints the
# configuration run-nginx rendered, once with the defaults, once with every
# variable set and once with invalid values, which must fall back to the
# default with a warning instead of reaching the configuration.
#
# Usage: tests/config-contract.sh IMAGE

set -uo pipefail

# the labels of every container this contract starts: the run of the machine queue and the checkout
OWNER="${E2E_OWNER:-$(printf '%s' "$(dirname "$(dirname "$(realpath "$0")")")" | sha256sum | cut -c1-8)}"
# every container of this invocation carries a label of its own, so a container the daemon created whose answer never
# arrived is found again by the label; the label of another invocation of this checkout is never swept
INVOCATION="${OWNER}-$$-$(date +%s%N)"
LABELS=(--label "claude.machine-run=${PACTA_LOCK_HOLDER_MACHINE:-}" --label "reverse-proxy.e2e-owner=${OWNER}" --label "reverse-proxy.invocation=${INVOCATION}")

IMAGE="${1:?usage: tests/config-contract.sh IMAGE}"

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

# The containers run inside `$(...)`, so what they must report is kept in files:
# LIVE holds one file per container that is not removed yet, named by its id, and
# stays until the removal of that container has succeeded, and FAILURES holds a
# line for every start, read or removal that failed. The last call, also after an
# interrupt, removes what is left by id and what the daemon lists under the label
# of this invocation, and turns a green run red when anything failed.
WORK=$(mktemp -d)
LIVE="${WORK}/live"
FAILURES="${WORK}/failures"
mkdir "${LIVE}"
: > "${FAILURES}"
finish() {
    local status=$? id listed seen=" "
    # the cleanup holds the lock: a second INT or TERM must not end it, so both are ignored until it is done
    trap '' INT TERM
    trap - EXIT
    if ! listed=$(docker ps -a --quiet --no-trunc --filter "label=reverse-proxy.invocation=${INVOCATION}" --filter "label=reverse-proxy.e2e-owner=${OWNER}"); then
        echo "the containers of this invocation could not be listed" >> "${FAILURES}"
        listed=""
    fi
    for id in "${LIVE}"/* ${listed}; do
        id="${id##*/}"
        [[ -n "${id}" && "${id}" != '*' && "${seen}" != *" ${id} "* ]] || continue
        seen+="${id} "
        if docker rm -f "${id}" > /dev/null 2>&1; then
            rm -f "${LIVE}/${id}"
        else
            echo "the container ${id} could not be removed" >> "${FAILURES}"
        fi
    done
    if [[ -s "${FAILURES}" ]]; then
        cat "${FAILURES}" >&2
        [[ ${status} -eq 0 ]] && status=1
    fi
    rm -rf "${WORK}"
    exit "${status}"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# the id that `docker run -d` printed last, left in CONTAINER_ID
_created_id() {
    local last="${1##*$'\n'}"
    [[ "${last}" =~ ^[0-9a-f]{64}$ ]] && CONTAINER_ID="${last}" || CONTAINER_ID=""
    [[ -n "${CONTAINER_ID}" ]]
}

# _effective [-e VAR=value ...]: the rendered configuration and the container log
# The output counts only when `nginx -T` succeeded with the rendered configuration and the log of the container was
# read; otherwise the failure goes into FAILURES and the output stays empty, so no case can pass on it.
_effective() {
    local container started output="" configured="" logs attempt
    if ! started=$(docker run -d --pull=never "${LABELS[@]}" -e DHPARAM=512 \
        -e "FORWARD=example.org backend:8080" "$@" "${IMAGE}" 2>&1) || ! _created_id "${started}"; then
        echo "the container could not be started: ${started}" >> "${FAILURES}"
        echo "the container could not be started: ${started}"
        return 1
    fi
    container="${CONTAINER_ID}"
    : > "${LIVE}/${container}"
    for attempt in $(seq 1 "${CONFIG_ATTEMPTS:-60}"); do
        if output=$(docker exec "${container}" /usr/sbin/nginx -T 2>&1) \
            && grep -q 'proxy_read_timeout' <<< "${output}"; then
            configured=yes
            break
        fi
        sleep "${CONFIG_PAUSE:-1}"
    done
    if [[ -z "${configured}" ]]; then
        echo "nginx -T of the container ${container} did not succeed with the rendered configuration in ${CONFIG_ATTEMPTS:-60} attempts: ${output}" >> "${FAILURES}"
        output=""
    fi
    if logs=$(docker logs "${container}" 2>&1); then
        [[ -n "${output}" ]] && output+=$'\n'"${logs}"
    else
        echo "the log of the container ${container} could not be read: ${logs}" >> "${FAILURES}"
        output=""
    fi
    # the record of the container stays until its removal has succeeded
    if docker rm -f "${container}" > /dev/null 2>&1; then
        rm -f "${LIVE}/${container}"
    else
        echo "the container ${container} could not be removed" >> "${FAILURES}"
    fi
    echo "${output}"
}

# _refused NAME VARIABLE [-e VAR=value ...]: the container stops by itself with a
# non-zero exit code before nginx starts, and its log names the variable
_refused() {
    local name="$1" variable="$2" container started state="" logs attempt
    shift 2
    if ! started=$(docker run -d --pull=never "${LABELS[@]}" -e DHPARAM=512 \
        -e "FORWARD=example.org backend:8080" "$@" "${IMAGE}" 2>&1) || ! _created_id "${started}"; then
        echo "the container could not be started: ${started}" >> "${FAILURES}"
        _fail "${name}" "the container could not be started"
        return
    fi
    container="${CONTAINER_ID}"
    : > "${LIVE}/${container}"
    for attempt in $(seq 1 "${CONFIG_ATTEMPTS:-60}"); do
        state=$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "${container}" 2>&1)
        [[ "${state}" == exited* ]] && break
        # an answer that names no state of a container ends the wait; the case fails on it
        [[ "${state}" =~ ^(created|running|restarting)\  ]] || break
        sleep "${CONFIG_PAUSE:-1}"
    done
    logs=$(docker logs "${container}" 2>&1)
    if docker rm -f "${container}" > /dev/null 2>&1; then
        rm -f "${LIVE}/${container}"
    else
        echo "the container ${container} could not be removed" >> "${FAILURES}"
    fi
    if [[ "${state}" == exited* && "${state}" != "exited 0" && "${logs}" == *"invalid ${variable} entry"* \
        && "${logs}" != *"STARTING PROCESS NGINX"* ]]; then
        _pass "${name}"
    else
        _fail "${name}" "state '${state}', log: ${logs}"
    fi
}

# _expect NAME OUTPUT "LINE..." : every expected text appears in the output
_expect() {
    local name="$1" output="$2" expected="$3" line
    while IFS= read -r line; do
        if ! grep -qF -- "${line}" <<< "${output}"; then
            _fail "${name}" "'${line}' not in the effective configuration"
            return
        fi
    done <<< "${expected}"
    _pass "${name}"
}

# _location OUTPUT MATCH : the directives of `location MATCH {` in the rendered
# configuration, without the line that opens it
_location() {
    local match="${2//\//\\/}"
    sed -n "/^  location ${match} {\$/,/^  }\$/p" <<< "$1" | tail -n +2
}

# _robots NAME OUTPUT VALUE : the template of mwaeckerlin/nginx renders
# X-Robots-Tag with exactly this value
_robots() {
    local name="$1" output="$2" value="$3"
    if grep -qE "add_header X-Robots-Tag +\"${value}\" +always;" <<< "${output}"; then
        _pass "${name}"
    else
        _fail "${name}" "no 'add_header X-Robots-Tag \"${value}\" always;' in the effective configuration"
    fi
}

echo "==> Config contract: settings from the environment"

if ! docker image inspect "${IMAGE}" > /dev/null 2>&1; then
    _fail "${IMAGE}_image_exists" "image not built — run 'npm run build' first"
else
    DEFAULTS=$(_effective)
    _expect settings_default "${DEFAULTS}" 'worker_connections 1024;
keepalive_timeout 65;
client_max_body_size 0;
client_body_buffer_size 128k;
proxy_buffers 32 4k;
proxy_connect_timeout 1200;
proxy_read_timeout 86400;
proxy_send_timeout 1200;
send_timeout 1200;
https "max-age=31536000";'
    _robots robots_tag_default "${DEFAULTS}" 'noindex, nofollow'

    ROBOTS=$(_effective -e "X_ROBOTS_TAG=googlebot: noindex, nofollow")
    _robots robots_tag_from_environment "${ROBOTS}" 'googlebot: noindex, nofollow'
    EMPTY_ROBOTS=$(_effective -e X_ROBOTS_TAG=)
    _robots robots_tag_empty "${EMPTY_ROBOTS}" ''

    SET=$(_effective -e WORKER_CONNECTIONS=512 -e KEEPALIVE_TIMEOUT=30s \
        -e CLIENT_MAX_BODY_SIZE=5m -e CLIENT_BODY_BUFFER_SIZE=64k -e "PROXY_BUFFERS=16 8k" \
        -e PROXY_CONNECT_TIMEOUT=30s -e PROXY_READ_TIMEOUT=600 -e PROXY_SEND_TIMEOUT=60s \
        -e SEND_TIMEOUT=90 -e HSTS_MAX_AGE=600)
    _expect settings_from_environment "${SET}" 'worker_connections 512;
keepalive_timeout 30s;
client_max_body_size 5m;
client_body_buffer_size 64k;
proxy_buffers 16 8k;
proxy_connect_timeout 30s;
proxy_read_timeout 600;
proxy_send_timeout 60s;
send_timeout 90;
https "max-age=600";'

    INVALID=$(_effective -e "PROXY_READ_TIMEOUT=10; return 200 injected" -e HSTS_MAX_AGE=forever \
        -e "PROXY_BUFFERS=many" -e CLIENT_MAX_BODY_SIZE=1x \
        -e 'X_ROBOTS_TAG=noindex" always; add_header X-Evil "1')
    _robots invalid_robots_tag_falls_back "${INVALID}" 'noindex, nofollow'
    _expect invalid_settings_fall_back "${INVALID}" 'proxy_read_timeout 86400;
https "max-age=31536000";
proxy_buffers 32 4k;
client_max_body_size 0;
ignoring invalid PROXY_READ_TIMEOUT=10; return 200 injected, using 86400
ignoring invalid HSTS_MAX_AGE=forever, using 31536000
ignoring invalid PROXY_BUFFERS=many, using 32 4k
ignoring invalid CLIENT_MAX_BODY_SIZE=1x, using 0
ignoring invalid X_ROBOTS_TAG=noindex" always; add_header X-Evil "1, using noindex, nofollow'
    if grep -qE 'return 200 injected|X-Evil' <<< "$(grep -v 'ignoring invalid' <<< "${INVALID}")"; then
        _fail "invalid_settings_not_injected" "the invalid value reached the configuration"
    else
        _pass "invalid_settings_not_injected"
    fi

    OIDC_FORWARD='FORWARD=example.org backend:8080
open.example.org backend:8080
group.example.org backend:8080/app'
    OIDC_ENTRIES='OIDC_AUTH=example.org oauth2-proxy:4180
group.example.org https://oauth2-proxy:4443 admins,ops
bad;host oauth2-proxy:4180
bad..host oauth2-proxy:4180
noport.example.org oauth2-proxy
badport.example.org oauth2-proxy:99999
open.example.org oauth2-proxy:4180 a"b
example.org/x other-proxy:4180'
    OIDC=$(_effective -e "${OIDC_FORWARD}" -e "${OIDC_ENTRIES}")
    _expect oidc_auth_rendered "${OIDC}" 'auth_request /oauth2/auth;
set $oidc_auth_args "";
set $oidc_auth_args "allowed_groups=admins,ops";
error_page 401 = /oauth2/start;
error_page 500 =502 /502.html;
proxy_set_header X-Auth-Request-User $oidc_user;
proxy_set_header X-Auth-Request-Groups $oidc_groups;
set $oauth2_proxy oauth2-proxy:4180;
set $oauth2_proxy oauth2-proxy:4443;
proxy_pass https://$oauth2_proxy/oauth2/auth?$oidc_auth_args;
proxy_set_header X-Auth-Request-Redirect $oidc_redirect;
proxy_set_header X-Auth-Request-User "";'
    _expect oidc_auth_invalid_ignored "${OIDC}" 'ignoring invalid OIDC_AUTH entry for bad;host
ignoring invalid OIDC_AUTH entry for bad..host
ignoring invalid OIDC_AUTH entry for noport.example.org
ignoring invalid OIDC_AUTH entry for badport.example.org
ignoring invalid OIDC_AUTH entry for open.example.org
ignoring OIDC_AUTH entry for example.org/x: host example.org already uses the oauth2-proxy http://oauth2-proxy:4180'
    if grep -qE 'bad;host|bad\.\.host|noport|badport|a"b|other-proxy' <<< "$(grep -v 'OIDC_AUTH entry' <<< "${OIDC}")"; then
        _fail "oidc_auth_invalid_not_injected" "an invalid entry reached the configuration"
    elif ! grep -qF 'set $oauth2_proxy oauth2-proxy:4180;' <<< "${OIDC}"; then
        _fail "oidc_auth_invalid_not_injected" "the valid entries beside the invalid ones are not in effect"
    else
        _pass "oidc_auth_invalid_not_injected"
    fi

    PASS_HEADERS=$(_effective -e "${OIDC_FORWARD}" -e "${OIDC_ENTRIES}" -e OIDC_AUTH_STRIP_HEADERS=off)
    if grep -qF 'proxy_set_header X-Auth-Request-User "";' <<< "${PASS_HEADERS}" \
        || ! grep -qF 'proxy_set_header X-Auth-Request-User $oidc_user;' <<< "${PASS_HEADERS}"; then
        _fail "oidc_auth_strip_headers_off" "hosts without OIDC still strip the headers, or OIDC hosts lost them"
    else
        _pass "oidc_auth_strip_headers_off"
    fi
    BAD_SWITCH=$(_effective -e "${OIDC_FORWARD}" -e "${OIDC_ENTRIES}" -e OIDC_AUTH_STRIP_HEADERS=maybe)
    _expect oidc_auth_strip_headers_invalid "${BAD_SWITCH}" 'ignoring invalid OIDC_AUTH_STRIP_HEADERS=maybe, using on
proxy_set_header X-Auth-Request-User "";'

    # without a valid OIDC_AUTH entry the configuration of every host stays as it was
    ONLY_INVALID=$(_effective -e "OIDC_AUTH=bad;host oauth2-proxy:4180")
    if grep -qE 'X-Auth-Request|auth_request|location /oauth2/' <<< "${DEFAULTS}"; then
        _fail "oidc_auth_absent_changes_nothing" "OIDC directives without OIDC_AUTH"
    elif grep -qE 'X-Auth-Request-User|auth_request|location /oauth2/' <<< "$(grep -v 'OIDC_AUTH entry' <<< "${ONLY_INVALID}")"; then
        _fail "oidc_auth_absent_changes_nothing" "OIDC directives with only an invalid OIDC_AUTH entry"
    elif ! grep -qF 'proxy_pass http://$tourl:8080;' <<< "${DEFAULTS}"; then
        _fail "oidc_auth_absent_changes_nothing" "the forward of example.org is missing"
    else
        _pass "oidc_auth_absent_changes_nothing"
    fi

    EXEMPT=$(_effective -e 'FORWARD=example.org backend:8080
example.org/alert backend:8080/alert' -e 'OIDC_AUTH=example.org oauth2-proxy:4180
example.org/alert off
unused.example.org oauth2-proxy:4180
offhost.example.org off')
    if [[ "$(grep -c 'auth_request /oauth2/auth;' <<< "${EXEMPT}")" -ne 1 ]] \
        || [[ "$(grep -c 'proxy_set_header X-Auth-Request-User "";' <<< "${EXEMPT}")" -ne 2 ]] \
        || ! grep -qF 'location /alert/ {' <<< "${EXEMPT}"; then
        _fail "oidc_auth_off_exempts_base_path" "/ must ask the oauth2-proxy, /alert and /alert/ must strip the headers without asking"
    else
        _pass "oidc_auth_off_exempts_base_path"
    fi
    _expect oidc_auth_unused_entry_warned "${EXEMPT}" 'OIDC_AUTH entry for unused.example.org matches no FORWARD rule and protects nothing
ignoring invalid OIDC_AUTH entry for offhost.example.org: off exempts a base path, <host>/<base> off'
    if grep -qF 'OIDC_AUTH entry for example.org/alert matches no FORWARD rule' <<< "${EXEMPT}"; then
        _fail "oidc_auth_used_entry_not_warned" "a used entry was named as unused"
    else
        _pass "oidc_auth_used_entry_not_warned"
    fi

    # every client copy of a user header and the cookies of the oauth2-proxy
    # stay away from the backends of a host with OIDC
    _expect oidc_auth_user_headers_and_cookie_removed "${EXEMPT}" 'proxy_set_header X-Forwarded-User "";
proxy_set_header X-Forwarded-Preferred-Username "";
proxy_set_header X-Auth-Request-Preferred-Username "";
proxy_set_header Remote-User "";
proxy_set_header Cookie $oidc_backend_cookie;
map $oidc_cookie_4 $oidc_backend_cookie {'
    if [[ "$(grep -c 'proxy_set_header Cookie $oidc_backend_cookie;' <<< "${EXEMPT}")" -ne 3 ]]; then
        _fail "oidc_auth_cookie_removed_on_every_location" "/, /alert and /alert/ must all forward the Cookie header without the oauth2-proxy cookies"
    else
        _pass "oidc_auth_cookie_removed_on_every_location"
    fi

    EXEMPT_PASS=$(_effective -e 'FORWARD=example.org backend:8080
example.org/alert backend:8080/alert
example.org/oauth2 backend:8080
other.example.org backend:8080' -e 'REDIRECT=example.org/oauth2 elsewhere.example' -e 'OIDC_AUTH=example.org oauth2-proxy:4180
example.org/alert off' -e OIDC_AUTH_STRIP_HEADERS=off)
    if ! grep -qF 'ignoring REDIRECT rule for example.org/oauth2: /oauth2/ of a host with OIDC_AUTH belongs to its oauth2-proxy' <<< "${EXEMPT_PASS}" \
        || grep -qF 'rewrite ^/oauth2' <<< "${EXEMPT_PASS}"; then
        _fail "oidc_auth_oauth2_redirect_refused" "a REDIRECT rule for /oauth2 of an OIDC host must be refused with a warning"
    else
        _pass "oidc_auth_oauth2_redirect_refused"
    fi
    if [[ "$(grep -c 'proxy_set_header Cookie $oidc_backend_cookie;' <<< "${EXEMPT_PASS}")" -ne 4 ]]; then
        _fail "oidc_auth_cookie_removed_on_every_host" "/, /alert, /alert/ and the host without an entry must all forward the Cookie header without the oauth2-proxy cookies"
    else
        _pass "oidc_auth_cookie_removed_on_every_host"
    fi
    COOKIE_NAME=$(_effective -e 'FORWARD=example.org backend:8080' -e 'OIDC_AUTH=example.org oauth2-proxy:4180' -e OIDC_AUTH_COOKIE_NAME=_my_session)
    BAD_COOKIE_NAME=$(_effective -e 'FORWARD=example.org backend:8080' -e 'OIDC_AUTH=example.org oauth2-proxy:4180' -e 'OIDC_AUTH_COOKIE_NAME=x|.*')
    if ! grep -qF '"~(?:^|;\s*)_my_session" "";' <<< "${COOKIE_NAME}" \
        || ! grep -qF '"~(?:^|;\s*)_oauth2_proxy" "";' <<< "${BAD_COOKIE_NAME}" \
        || ! grep -qF 'ignoring invalid OIDC_AUTH_COOKIE_NAME=x|.*, using _oauth2_proxy' <<< "${BAD_COOKIE_NAME}"; then
        _fail "oidc_auth_cookie_name" "OIDC_AUTH_COOKIE_NAME must name the removed cookies, and an invalid name must fall back to _oauth2_proxy"
    else
        _pass "oidc_auth_cookie_name"
    fi
    if [[ "$(grep -c 'proxy_set_header X-Auth-Request-User "";' <<< "${EXEMPT_PASS}")" -ne 2 ]]; then
        _fail "oidc_auth_exempt_path_always_strips" "with OIDC_AUTH_STRIP_HEADERS=off, /alert and /alert/ of the OIDC host must remove the headers and other.example.org must pass them"
    else
        _pass "oidc_auth_exempt_path_always_strips"
    fi
    if ! grep -qF 'ignoring FORWARD rule for example.org/oauth2: /oauth2/ of a host with OIDC_AUTH belongs to its oauth2-proxy' <<< "${EXEMPT_PASS}" \
        || [[ "$(grep -c 'location /oauth2/ {' <<< "${EXEMPT_PASS}")" -ne 1 ]]; then
        _fail "oidc_auth_oauth2_forward_refused" "a FORWARD rule for /oauth2 of an OIDC host must be refused with a warning"
    else
        _pass "oidc_auth_oauth2_forward_refused"
    fi

    # a base path is served with and without the trailing slash by the same
    # directives, so /alert gets no 301 to /alert/; /alertx is no base path
    BASE=$(_effective -e 'FORWARD=example.org backend:8080
example.org/alert backend:8080/alert
example.org/app backend:8080' -e 'OIDC_AUTH=example.org oauth2-proxy:4180
example.org/alert off')
    ALERT_EXACT=$(_location "${BASE}" '= /alert')
    ALERT_SLASH=$(_location "${BASE}" '/alert/')
    APP_EXACT=$(_location "${BASE}" '= /app')
    APP_SLASH=$(_location "${BASE}" '/app/')
    if [[ -z "${ALERT_EXACT}" || "${ALERT_EXACT}" != "${ALERT_SLASH}" ]] \
        || [[ -z "${APP_EXACT}" || "${APP_EXACT}" != "${APP_SLASH}" ]]; then
        _fail "base_path_without_slash" "location = /alert and = /app must carry the directives of /alert/ and /app/"
    elif ! grep -qF 'proxy_set_header X-Auth-Request-User "";' <<< "${ALERT_EXACT}" \
        || ! grep -qF 'proxy_set_header Cookie $oidc_backend_cookie;' <<< "${ALERT_EXACT}" \
        || grep -qF 'auth_request' <<< "${ALERT_EXACT}" \
        || ! grep -qF 'auth_request /oauth2/auth;' <<< "${APP_EXACT}"; then
        _fail "base_path_without_slash" "= /alert must be exempted with the headers and cookies removed, = /app protected"
    elif grep -qE '^ *location (/alert|/app) \{' <<< "${BASE}" || grep -qF 'location = / {' <<< "${BASE}"; then
        _fail "base_path_without_slash" "a prefix location without the slash would also take /alertx; the host root needs no exact location"
    else
        _pass "base_path_without_slash"
    fi

    if [[ "$(grep -cF 'if ($request_uri ~* "^[^?]*(/|\x5c|%2f|%5c)(\.|%2e){1,2}(/|\x5c|%2f|%5c|;|%3b|\?|$)") {' <<< "${DEFAULTS}")" -lt 1 ]]; then
        _fail "dot_segments_refused" "the server of example.org does not refuse dot segments"
    else
        _pass "dot_segments_refused"
    fi

    BOTH=$(_effective -e "FORWARD=both.example.org backend:8080" \
        -e "BASIC_AUTH=both.example.org tester:\$apr1\$Xy9pQ2mn\$pYU9MCeo8MzT0F8vO5u3Q/" \
        -e "OIDC_AUTH=both.example.org oauth2-proxy:4180")
    if ! grep -qF 'ignoring OIDC_AUTH for both.example.org: basic authentication protects it already, remove one of the two' <<< "${BOTH}"; then
        _fail "oidc_auth_refused_beside_basic_auth" "no warning for the host named in BASIC_AUTH and OIDC_AUTH"
    elif grep -qF 'auth_request /oauth2/auth;' <<< "${BOTH}" || ! grep -qF 'auth_basic "both.example.org";' <<< "${BOTH}"; then
        _fail "oidc_auth_refused_beside_basic_auth" "the host is not protected by basic authentication alone"
    else
        _pass "oidc_auth_refused_beside_basic_auth"
    fi

    # PROXY protocol: off by default; with yes every server block on 8080 gets
    # a twin on 18080 proxy_protocol, the default server too, and the networks
    # of PROXY_TRUSTED_NETWORKS, default RFC 1918, become set_real_ip_from in
    # each of them; the log format `full` of mwaeckerlin/nginx names
    # $proxy_protocol_addr, so only the directives count
    if grep -qE 'proxy_protocol( default_server)?;|set_real_ip_from|real_ip_header' <<< "${DEFAULTS}"; then
        _fail "proxy_protocol_default_off" "the configuration without PROXY_PROTOCOL carries a PROXY directive"
    else
        _pass "proxy_protocol_default_off"
    fi
    PROXY=$(_effective -e PROXY_PROTOCOL=yes)
    _expect proxy_protocol_rendered "${PROXY}" 'listen 18080 proxy_protocol default_server;
listen [::]:18080 proxy_protocol default_server;
include /etc/nginx/default-server.conf;
set_real_ip_from 10.0.0.0/8;
set_real_ip_from 172.16.0.0/12;
set_real_ip_from 192.168.0.0/16;
real_ip_header proxy_protocol;'
    PLAIN_SERVERS=$(grep -cxF '  listen 8080;' <<< "${PROXY}")
    PROXY_SERVERS=$(grep -cxF '  listen 18080 proxy_protocol;' <<< "${PROXY}")
    if [[ "${PLAIN_SERVERS}" -lt 1 || "${PLAIN_SERVERS}" -ne "${PROXY_SERVERS}" ]]; then
        _fail "proxy_protocol_every_server" "every generated server block on 8080 needs its twin on 18080 proxy_protocol"
    else
        _pass "proxy_protocol_every_server"
    fi
    # the PROXY blocks and the PROXY default server each carry the header source,
    # and no block on 8080 listens on the PROXY port as well
    AFTER_PLAIN_LISTEN=$(grep -A1 -xF '  listen 8080;' <<< "${PROXY}")
    if [[ "$(grep -cxF '  real_ip_header proxy_protocol;' <<< "${PROXY}")" -ne $((PROXY_SERVERS + 1)) ]] \
        || grep -qF 'proxy_protocol' <<< "${AFTER_PLAIN_LISTEN}"; then
        _fail "proxy_protocol_own_servers" "the PROXY listeners must have server blocks of their own with real_ip_header proxy_protocol"
    else
        _pass "proxy_protocol_own_servers"
    fi
    NETWORKS=$(_effective -e PROXY_PROTOCOL=yes -e 'PROXY_TRUSTED_NETWORKS=10.0.1.0/24, 2001:db8::/32,192.0.2.7')
    _expect proxy_trusted_networks_from_environment "${NETWORKS}" 'set_real_ip_from 10.0.1.0/24;
set_real_ip_from 2001:db8::/32;
set_real_ip_from 192.0.2.7;
real_ip_header proxy_protocol;'
    if grep -qF 'set_real_ip_from 172.16.0.0/12;' <<< "${NETWORKS}"; then
        _fail "proxy_trusted_networks_replace_default" "the default networks stay beside PROXY_TRUSTED_NETWORKS"
    else
        _pass "proxy_trusted_networks_replace_default"
    fi
    # a list of commas alone holds no entry and takes the default
    COMMAS=$(_effective -e PROXY_PROTOCOL=yes -e 'PROXY_TRUSTED_NETWORKS= , ')
    _expect proxy_trusted_networks_without_entries "${COMMAS}" 'set_real_ip_from 10.0.0.0/8;
set_real_ip_from 172.16.0.0/12;
set_real_ip_from 192.168.0.0/16;'
    _refused proxy_trusted_networks_prefix_refused PROXY_TRUSTED_NETWORKS \
        -e PROXY_PROTOCOL=yes -e 'PROXY_TRUSTED_NETWORKS=10.0.2.0/24,10.0.0.0/33'
    _refused proxy_trusted_networks_ipv6_prefix_refused PROXY_TRUSTED_NETWORKS \
        -e PROXY_PROTOCOL=yes -e 'PROXY_TRUSTED_NETWORKS=::1/129'
    _refused proxy_trusted_networks_address_refused PROXY_TRUSTED_NETWORKS \
        -e PROXY_PROTOCOL=yes -e 'PROXY_TRUSTED_NETWORKS=300.1.1.1'
    _refused proxy_trusted_networks_directive_refused PROXY_TRUSTED_NETWORKS \
        -e PROXY_PROTOCOL=yes -e 'PROXY_TRUSTED_NETWORKS=10.0.0.0/8;real_ip_header'
    _refused proxy_trusted_networks_refused_while_off PROXY_TRUSTED_NETWORKS \
        -e 'PROXY_TRUSTED_NETWORKS=proxy.example.org'
    BAD_PROXY_SWITCH=$(_effective -e PROXY_PROTOCOL=maybe)
    if ! grep -qF 'ignoring invalid PROXY_PROTOCOL=maybe, using no' <<< "${BAD_PROXY_SWITCH}" \
        || ! grep -qF 'proxy_read_timeout' <<< "${BAD_PROXY_SWITCH}" \
        || grep -qE 'proxy_protocol( default_server)?;|set_real_ip_from|real_ip_header' <<< "${BAD_PROXY_SWITCH}"; then
        _fail "proxy_protocol_invalid_switch" "PROXY_PROTOCOL=maybe must fall back to no with a warning"
    else
        _pass "proxy_protocol_invalid_switch"
    fi

    # FORWARDED_TRUSTED_NETWORKS of mwaeckerlin/nginx: off by default; a list
    # takes the client address from X-Forwarded-For at http level
    if grep -qF 'real_ip_header X-Forwarded-For;' <<< "${DEFAULTS}"; then
        _fail "forwarded_default_off" "the configuration without FORWARDED_TRUSTED_NETWORKS reads X-Forwarded-For"
    else
        _pass "forwarded_default_off"
    fi
    FORWARDED=$(_effective -e 'FORWARDED_TRUSTED_NETWORKS=10.0.0.0/8, 2001:db8::/32')
    _expect forwarded_rendered "${FORWARDED}" 'set_real_ip_from 10.0.0.0/8;
set_real_ip_from 2001:db8::/32;
real_ip_header X-Forwarded-For;
real_ip_recursive on;'
    _refused forwarded_invalid_refused FORWARDED_TRUSTED_NETWORKS -e 'FORWARDED_TRUSTED_NETWORKS=10.0.0.0/8,proxy'
fi

echo ""
echo "==> Config contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
