- 2026-12-14 **2.0.18**
    - The OIDC test and the lookup of the Authentik release close every HTTP answer they read with Python's urllib. On `python:slim`, now Python 3.15, an answer left open is reported as a warning, and the suite counts a warning as an error, so the first Chromium case of 2.0.17 failed in its setup.

- 2026-12-14 **2.0.17**
    - The test images take the current Python and Playwright releases: the OIDC runner is built on `python:slim` with Playwright, Chromium and Firefox installed by pip and `playwright install`, in place of `mcr.microsoft.com/playwright/python:v1.60.0-noble` with `playwright==1.60.0`, the other test images and services use `python:slim` in place of `python:3.12-slim`, and the PHP backends of the test stacks use `php:fpm-alpine` in place of `php:8-fpm-alpine`. The OIDC runner sets `PIP_ROOT_USER_ACTION=ignore`, so its build prints no warning about pip running as root.

- 2026-12-14 **2.0.16**
    - The OIDC test suite signs in through the newest Authentik release; it used the 2026.8 releases before. Before every run it reads the releases of Authentik from GitHub and takes the highest version that is published and not a pre-release. A run that cannot read the release stops before it starts anything, with a message that names the cause, and a run whose release has no image on ghcr yet stops before the build. A token in `GITHUB_TOKEN` or `GH_TOKEN` raises the rate limit of the GitHub API and goes over https to `api.github.com` only.

- 2026-12-10 **2.0.15**
    - `PROXY_PROTOCOL=yes` opens `18080` and `18443` beside `8080` and `8443` for connections that start with a PROXY protocol header v1 or v2, such as from HAProxy in front of a Docker Swarm; from an address of `PROXY_TRUSTED_NETWORKS`, default `10.0.0.0/8,172.16.0.0/12,192.168.0.0/16`, the client address of the header stands in the access log and reaches the backends in `X-Real-IP` and `X-Forwarded-For`; an entry of `PROXY_TRUSTED_NETWORKS` that is no address stops the start
    - `FORWARDED_TRUSTED_NETWORKS` of `mwaeckerlin/nginx` takes the client address on `8080` and `8443` from `X-Forwarded-For` of a listed proxy; empty by default, and never on the PROXY ports
    - Built on `mwaeckerlin/nginx` 1.3.15, whose access log names the client address

- 2026-12-10 **2.0.14**
    - The submodule `letsencrypt` is at 2.0.8, whose README explains domain grouping, first issuance against staging, scheduled renewal and how to check the certificate the web server serves.

- 2026-12-02 **2.0.13**
    - The HTTPS e2e stack keeps the owner `somebody` on the certificate and acme volumes: only the helper fills them, and the proxy and letsencrypt containers mount them without a copy from their images, which had replaced the owner with root and made the helper fail. The helper creates `live`, which the images used to bring along. A stack that does not start prints the logs of its services.
    - The submodule `letsencrypt` is at 2.0.7.

- 2026-12-01 **2.0.12**
    - `npm test` no longer builds the product image before its checks, which build their own private test image; the extra build resolved the parent images again and could build the whole image a second time in the pipeline
    - Publication diagrams show the run-specific architecture tags and explain that these staging tags remain in the registry. Runtime tags keep their existing names.

- 2026-12-01 **2.0.11**
    - The maintenance, not found and no-access pages of a configured host are sent as `text/html; charset=utf-8`; curl, scripts and monitoring checks, which read no meta tag, showed «Dienst nicht verfÃ¼gbar» before
    - A push never cancels a pipeline that a person started by hand
    - Includes letsencrypt 2.0.5

- 2026-12-01 **2.0.10**
    - The end to end test reads the German maintenance page as UTF-8, as its meta tag declares; it read «verfügbar» as ISO-8859-1 and failed in the pipeline

- 2026-12-01 **2.0.9**
    - A push cancels the running pipeline of an earlier commit of the same branch

- 2026-12-01 **2.0.8**
    - A forward with a base path also serves the base path without the trailing slash: a POST to `/alert` reaches the backend with its body, under the same authentication as `/alert/`; before, the proxy answered it with a 301 to `/alert/`, which Alertmanager and Grafana do not follow, so their alerts never arrived
    - A browser in a language without its own maintenance page, such as French, gets the English one; it got a 404 before
    - A forwarded host, or one of its base paths, can require a sign-in at an OpenID Connect identity provider such as Authentik: `OIDC_AUTH` names per host and base path an oauth2-proxy and optionally the groups whose members pass; the backend receives the user, email and groups in `X-Auth-Request-User`, `X-Auth-Request-Email` and `X-Auth-Request-Groups`, WebSockets keep working, and a location with basic authentication keeps it and refuses an OIDC entry with a warning
    - `<host>/<base> off` in `OIDC_AUTH` exempts a base path from the sign-in of its host, such as a webhook with its own token; an `OIDC_AUTH` entry that no forward rule reaches is named in a warning
    - With a valid `OIDC_AUTH` entry, the proxy removes every client copy of the user headers, `X-Auth-Request-*`, `X-Forwarded-User` and its kind and `Remote-User`, so no backend can be given a forged user; on a host with an entry it always does and also keeps the session cookies of the oauth2-proxy away from the backend, on a host without one `OIDC_AUTH_STRIP_HEADERS=off` passes the headers, and without a valid entry nothing changes
    - `OIDC_AUTH_COOKIE_NAME` names the cookies of the oauth2-proxy, default `_oauth2_proxy`; while OIDC is in use they never reach a backend of any host, and a request with more of them than the proxy removes reaches the backend without cookies
    - A path with a dot segment, `/../` or `/./`, also behind or before a backslash, before a semicolon, or percent encoded, answers 400; before, `/session/../alert/x` took the rule of `/alert/` without the sign-in or basic authentication of `/`, and a backend that routes the raw path served `/session`
    - `BIND_ADDRESS` limits the ports that the compose file of this repository and the examples of the README publish to one address of the host, `127.0.0.1` for the local machine alone; without it they stay on every address, IPv4 and IPv6, as before
    - The answer to an unconfigured host carries `X-Robots-Tag: noindex, nofollow`; `X_ROBOTS_TAG` sets another value, an empty one leaves the header out, and a value with other characters than letters, digits, spaces and `,:._+/-` is replaced by the default with a warning

- 2026-10-24 **2.0.7**
    - The HTTPS test starts its second proxy after the first: both fill the empty certificate volume from the image, and two at once failed on the GitHub runner with «mkdir …/live: file exists»

- 2026-10-23 **2.0.6**
    - Only the ACME challenge below `/.well-known/acme-challenge/` is answered by the proxy; every other path below `/.well-known/` reaches the backend, as Nextcloud needs it for `webfinger`, `nodeinfo`, `caldav` and `carddav`, which its administration reported as missing

- 2026-10-22 **2.0.5**
    - Basic authentication without a mounted file: `BASIC_AUTH` holds `<host>[/<base>] <user>:<password hash>` per line, `BASIC_AUTH_FILE` names a file with the same content such as a docker secret; mounted htpasswd files keep working and win for the same host
    - Request size, buffers and timeouts are set at container start: `CLIENT_MAX_BODY_SIZE`, `CLIENT_BODY_BUFFER_SIZE`, `PROXY_BUFFERS`, `PROXY_CONNECT_TIMEOUT`, `PROXY_READ_TIMEOUT`, `PROXY_SEND_TIMEOUT`, `SEND_TIMEOUT`, `WORKER_CONNECTIONS` and `KEEPALIVE_TIMEOUT`, each with the value used so far as default
    - `HSTS_MAX_AGE` sets the lifetime of `Strict-Transport-Security`, default one year as before
    - An invalid value of these settings is replaced by its default with a warning, so it can neither stop the proxy nor add a directive
    - The proxy starts with the newest mwaeckerlin/nginx, whose configuration expects `WORKER_CONNECTIONS`, `CLIENT_MAX_BODY_SIZE` and `KEEPALIVE_TIMEOUT`

- 2026-09-26 **2.0.4**
    - Includes letsencrypt 2.0.3, whose end to end test no longer fails when the second certificate is issued a moment later

- 2026-09-26 **2.0.3**
    - The test suite installs its Python packages without a warning

- 2026-09-26 **2.0.2**
    - Security: a realm name in `BASIC_AUTH_REALM` that closed the quote could switch the password protection off; such a realm is now ignored with a warning and the host name serves as realm
    - The image is published for amd64 and arm64 under one tag, built and published automatically on every change and every week

- 2026-07-17 **2.0.1**
    - Hardening after a static security review:
        - Malformed or hostile forward/redirect rules are rejected with a warning instead of being written into the web server configuration, so one bad rule can no longer take all virtual hosts down.
        - Proxied responses now carry exactly one `Referrer-Policy` and one `X-Content-Type-Options: nosniff` header, replacing backend copies.
        - The HSTS lifetime is raised to one year.
    - The demo compose file configures the routing at runtime again (build arguments stopped working with 2.0.0) and no longer suggests weak Diffie-Hellman parameters.
    - The image build context is reduced to the files the image needs; the image build and the test suites run without warnings.

- 2026-07-16 **2.0.0**
    - Configuration is applied again when the container starts, not when the image is built — you no longer rebuild the image to change the routing.
        - Rules are read from the environment variables `FORWARD` and `REDIRECT` and/or from a mounted file `/config/reverse-proxy.conf`.
        - Both sources are combined; if the same host is defined in both, the file wins.
        - The configuration file is watched and applied immediately on change, the same way certificate changes are.
    - Simplified configuration file syntax: the `--forward` / `--redirect` prefix is dropped; write `forward …` / `redirect …`.
    - Forwarded hosts can again be protected with HTTP basic authentication by mounting a htpasswd file under `/etc/nginx/basic-auth`.
    - New certificates and renewals are now detected reliably, including newly added domains, and applied without downtime.
    - The Diffie-Hellman parameters are generated once when the container first starts (strong by default) and kept, instead of a weak placeholder baked into the image; a ready-made file can be provided to skip generation.
    - The proxy shuts down cleanly when the container is stopped.
    - The companion certificate image (mwaeckerlin/letsencrypt) is now headless (lego instead of certbot); it keeps publishing certificates under `/etc/letsencrypt/live/<domain>/`, so the proxy needs no change.
    - Migration notes for existing deployments:
        - Remove the `--` prefix from the configuration file.
        - Move the forward/redirect rules from build arguments to the `FORWARD`/`REDIRECT` environment variables or the configuration file.
        - Remove any `command: /start.sh` override; the container starts on its own.
        - Map the public ports to the container ports `8080` and `8443`, e.g. `80:8080` and `443:8443`.
