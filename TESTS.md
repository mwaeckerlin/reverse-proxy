# Tests

Register of all tests, sorted by the [FEATURES.md](FEATURES.md) number each test covers. `npm test` runs everything; the guard `tests/docs-contract.sh` fails when a feature has no test entry here or a test carries a skip marker.

## End-to-end HTTP

pytest runs against the real compose stack of `tests/e2e/`.

- **F1** `test_forward.py` › test_localhost_forwarded_to_localserver, test_demo_forwarded_to_demo_backend, test_test_forwarded_to_test_backend — each host reaches its backend.
- **F1** `test_forward.py` › test_forward_isolates_backends — a host never reaches another host's backend.
- **F1** `test_forward.py` › test_path_based_forward, test_path_forward_leaves_root_unconfigured — a forward with a base path, and the root of that host stays unconfigured.
- **F2** `test_redirect.py` › test_extern_redirects_permanently, test_redirect_with_base_path, test_redirect_base_leaves_other_paths — permanent redirects, with and without base path.
- **F2** `test_file_config.py` › test_file_redirect_is_permanent — a redirect from the file.
- **F3** `test_redirect.py` › test_www_prefix_redirects_to_bare_host — `www.` goes to the bare host.
- **F4** `test_mixed_config.py` › test_env_only_rule_applies — a rule from the environment.
- **F5** `test_file_config.py` › test_file_forward_is_served, test_file_unknown_host_not_forwarded — a forward from the file, nothing else is forwarded.
- **F6** `test_mixed_config.py` › test_file_only_rule_applies, test_file_wins_on_conflict — both sources, the file wins.
- **F7** `test_reload.py` › test_config_file_change_reloads_route — writing the file reloads the route.
- **F7** `tests/e2e-https/test_https.py` › test_https_serves_backend_after_certificate_issued — the certificate that appears is served without a restart.
- **F8** `test_invalid_config.py` › test_valid_rule_after_invalid_is_served, test_invalid_forward_creates_no_route, test_other_hosts_unaffected_by_invalid_rules — invalid rules are dropped, the rest works.
- **F9** `test_maintenance.py` › test_unreachable_backend_returns_maintenance_502, test_unknown_host_is_not_forwarded — maintenance and not found pages.
- **F9** `test_maintenance.py` › test_maintenance_page_for_a_language_without_its_own_page — a browser asking for French gets the English maintenance page with 502, one asking for German the German page (regression: every language without its own page got 404 in place of the maintenance page).
- **F9** `test_maintenance.py` › test_maintenance_page_names_its_charset — the German and the English maintenance page arrive with `Content-Type: text/html; charset=utf-8`, and requests, which reads no meta tag, decodes «Dienst nicht verfügbar» correctly (regression: the header named no charset, and such clients showed «verfÃ¼gbar»).
- **F10** `test_basic_auth.py` › test_no_credentials_is_unauthorized, test_wrong_credentials_is_unauthorized, test_correct_credentials_pass_through — the protection works.
- **F10** `test_basic_auth.py` › test_default_realm_is_the_host, test_realm_from_environment — the realm is the host, or `BASIC_AUTH_REALM`.
- **F10** `test_basic_auth.py` › test_hostile_realm_keeps_the_protection — a realm that closes the quote is ignored and the host stays protected (regression: `x"; auth_basic off; #` switched the protection off).
- **F18** `test_basic_auth_env.py` › test_env_entry_requires_credentials, test_env_entry_refuses_wrong_password, test_env_entry_passes_correct_credentials — a `BASIC_AUTH` entry protects the host with the host as realm; the invalid `../escape` entry before it is ignored.
- **F18** `test_basic_auth_env.py` › test_env_entry_for_base_path_wins_over_host_entry — the entry of `envsecret/admin` decides for that path, the host's user is refused there.
- **F18** `test_basic_auth_env.py` › test_secret_file_entry_protects_host — an entry of `BASIC_AUTH_FILE` protects its host.
- **F18** `test_basic_auth_env.py` › test_mounted_file_wins_over_env_entry — with a mounted htpasswd and an entry for the same host, only the mounted user passes.
- **F11** `test_proxy_redirect.py` › test_backend_redirect_is_rewritten_to_the_public_host, test_proxy_redirect_off_passes_the_backend_address — rewriting and `PROXY_REDIRECT_OFF`.
- **F12** `test_headers.py` › test_headers_added_for_headerless_backend, test_headers_not_duplicated_for_backend_with_own_headers — the headers, exactly once.
- **F12** `tests/e2e-https/test_https.py` › test_https_sets_hsts_header, test_https_sets_hsts_header_on_own_responses — HSTS for one year on forwarded responses and on the proxy's own.
- **F12** `tests/e2e-https/test_https.py` › test_hsts_max_age_from_environment — a second proxy with `HSTS_MAX_AGE=600` sends that lifetime on forwarded and own responses.
- **F13** `test_well_known.py` › test_well_known_reaches_the_backend, test_acme_challenge_is_answered_by_the_proxy — `/.well-known/webfinger` gets the backend's answer, the ACME challenge the proxy's own (regression: the proxy answered every `/.well-known` path itself, so Nextcloud never saw `webfinger`, `nodeinfo`, `caldav` and `carddav`).
- **F14** `test_startup.py` › test_proxy_boots_via_default_command — every proxy of the stack generates its DH parameters (`DHPARAM=512`, no file) and boots.
- **F15** `test_startup.py` › test_proxy_boots_via_default_command — the container boots without a command override.
- **F19** `test_limits.py` › test_body_without_limit_is_forwarded, test_body_over_limit_is_refused — no limit by default, 413 over `CLIENT_MAX_BODY_SIZE=1k`.
- **F19** `test_limits.py` › test_slow_backend_within_default_read_timeout, test_slow_backend_over_read_timeout — a backend that answers after three seconds reaches the client by default, and gets the 504 page within three seconds with `PROXY_READ_TIMEOUT=1s`.
- **F19** `test_limits.py` › test_invalid_value_cannot_inject_a_directive — a `PROXY_SEND_TIMEOUT` carrying `; return 200 injected` neither stops the proxy nor answers for the backend.
- **F21** `test_headers.py` › test_unknown_host_carries_default_robots_tag — an unconfigured host gets the 404 page with `X-Robots-Tag: noindex, nofollow` while `X_ROBOTS_TAG` is not set.

## End-to-end HTTPS

pytest runs against the stack of `tests/e2e-https/`, which brings its own ACME server.

- **F13** `test_https.py` › test_https_serves_backend_after_certificate_issued, test_https_presents_the_issued_certificate, test_http_redirects_to_https_once_secured, test_www_over_http_redirects_to_https — the issued certificate is served, HTTP goes to HTTPS.
- **F14** `test_https.py` › test_https_serves_backend_after_certificate_issued — a ready-made `dhparam.pem` on `DHPARAM_FILE` is used as it is.

## End-to-end OIDC

Playwright with pytest runs in Chromium and in Firefox against the stack of `tests/e2e-oidc/`: Authentik with its database, bootstrapped by a blueprint with the groups `rp-users` and `rp-admins`, the users `rp-user` (rp-users) and `rp-admin` (both), the provider and the application; an oauth2-proxy; the proxies `revproxy-oidc` and `revproxy-oidc-pass`; a backend that echoes the request headers and WebSocket messages. `tests/run-oidc-e2e.sh` generates every secret for the run.

- **F1, F22** `test_oidc.py` › test_dot_segments_never_reach_another_rule — raw request lines `/session/../alert/x`, `/session/%2e%2e/alert/x`, `/session%2F..%2Falert/x`, `/alert/../x`, `/x/./alert/y`, `/x/%2E%2E/alert/y`, `/alert/..\session`, `/alert/%2e%2e%5csession`, `/alert/..;/session` and `/alert/..%3b/session` answer 400, and `/alert/../x` does on the HTTPS host and on the host without OIDC too; `/alertx` goes to the sign-in, `/alert` reaches the backend as `/alert`, and `/alert/a...b/.well-known` reaches the backend unchanged (regression: dot segments took the exempted rule of `/alert/` while the backend got `/session`).
- **F22** `test_oidc.py` › test_anonymous_request_goes_to_authentik — a request without a session answers 302 to the authorize endpoint of Authentik, and the browser lands on the Authentik sign-in form.
- **F22** `test_oidc.py` › test_sign_in_returns_to_the_page_with_the_user_headers — after the sign-in the browser is back at `/hello?a=1&b=2`, and the backend receives `rp-user`, its email and the group `rp-users`.
- **F22** `test_oidc.py` › test_user_outside_the_allowed_group_is_refused, test_member_of_the_allowed_group_passes — on the host limited to `rp-admins`, `rp-user` gets 403 with the no-access page of `mwaeckerlin/nginx` and `rp-admin` reaches the backend.
- **F22** `test_oidc.py` › test_no_redirect_to_a_foreign_site — a sign-in started at `/oauth2/start?rd=https://evil.example/` or at `//evil.example/` ends on `/` of the host, `/oauth2/sign_out?rd=https://evil.example/` never redirects there, and `//evil.example/` without a session goes to Authentik.
- **F22** `test_oidc.py` › test_sign_out_ends_the_session — `/oauth2/sign_out` with `rd` to the end-session page of Authentik ends both sessions; the next request goes to the sign-in form again.
- **F22** `test_oidc.py` › test_forged_user_headers_never_reach_the_backend — forged `X-Auth-Request-User`, `-Email` and `-Groups` of a signed-in client, also in lower case, are replaced by those of its session, the other user headers never arrive, and `X_Auth_Request_User` with underscores is dropped by nginx.
- **F22** `test_oidc.py` › test_websocket_through_the_protected_host — a signed-in browser opens a WebSocket through the protected host and the backend sees its user, also when the upgrade request carries a forged `X-Auth-Request-User`; without a session the WebSocket fails.
- **F22** `test_oidc.py` › test_basic_auth_host_is_unchanged — a host with basic authentication answers 401 with its realm and passes the right credentials, and so does a host named in both `BASIC_AUTH` and `OIDC_AUTH`, whose OIDC entry is refused.
- **F22** `test_oidc.py` › test_host_without_auth_is_unchanged — a host without authentication answers at once, with its own URL and no user headers.
- **F22** `test_oidc.py` › test_exempted_path_needs_no_sign_in_and_gets_no_user_headers — `protected/alert off`: an anonymous request with forged user headers reaches the backend at `/alert/hook` without them, while `/other` of the same host still goes to the sign-in.
- **F1, F22** `test_oidc.py` › test_post_to_the_exempted_base_path_without_slash_reaches_the_backend — a POST of an Alertmanager message to the exempted `/alert`, and to `/alert?source=grafana`, reaches the backend with method, path and body unchanged, without the forged user headers and the oauth2-proxy cookie it carried; a POST to `/alertx` goes to the sign-in (regression: the proxy answered `/alert` with a 301 to `/alert/`, which Alertmanager and Grafana do not follow for POST).
- **F1, F22** `test_oidc.py` › test_protected_base_path_without_slash_goes_to_sign_in — `/app`, `/app?x=1` and `/app/` of the base path `protected/app`, which the entry of its host protects, go to the sign-in, never to a 301; after the sign-in the backend receives `/app` with the user.
- **F22** `test_oidc.py` › test_sign_in_over_https_sets_a_secure_cookie — on the HTTPS host `secure` with a self-signed certificate made when the stack is built, the sign-in asks Authentik for the callback `https://secure:8443/oauth2/callback`, the session cookie is marked `Secure`, `HttpOnly` and `SameSite=Lax`, and the backend receives the user, not the forged headers sent with the request, with HSTS on the answer.
- **F22** `test_oidc.py` › test_unreachable_oauth2_proxy_shows_the_maintenance_page — a host whose oauth2-proxy does not exist answers 502 with the maintenance page.
- **F23** `test_oidc.py` › test_forged_user_headers_never_reach_the_backend, test_basic_auth_host_is_unchanged, test_host_without_auth_is_unchanged — forged user headers to a host without authentication and to a host with basic authentication are removed by default.
- **F23** `test_oidc.py` › test_forged_headers_pass_unprotected_hosts_when_stripping_is_off — with `OIDC_AUTH_STRIP_HEADERS=off` they pass a host without authentication, a protected host still sends an anonymous request with forged headers to the sign-in, and its exempted `passprotected/hook` removes them all the same.
- **F1, F22** `test_oidc.py` › test_paths_with_dots_but_no_dot_segment_pass — `/alert/x?next=/../y`, `/.well-known/webfinger` and `/a..b` reach the backend unchanged on the host without OIDC and the exempted path, and go to the sign-in on the HTTP and HTTPS hosts with OIDC.
- **F23** `test_oidc.py` › test_session_cookie_never_reaches_the_backend — after the sign-in the backend receives exactly `app=kept`; on the exempted path and on the host without an entry, the Cookie headers `_oauth2_proxy=forged; app=kept; _oauth2_proxy_csrf=x` and `app=kept; _oauth2_proxy=x` arrive as `app=kept`, `a=1; _oauth2_proxy_1=x; b=2; _oauth2_proxy_2=y` as `a=1; b=2`, and `_oauth2_proxy=x` alone and five `_oauth2_proxy*` cookies beside `app=kept` arrive as no Cookie header at all.

## Compose contract

- **F20** `tests/compose-contract.sh` › docker-compose_ports_bind_address, readme_example_ports_bind_address, selftest_fixed_address_detected — every port published in `docker-compose.yaml` and in the YAML examples of the README starts with `${BIND_ADDRESS:+${BIND_ADDRESS:-}:}`, and an entry without it or with a fixed default address is detected.
- **F20** `tests/compose-contract.sh` › docker-compose_rendered_every_address, docker-compose_renders_without_warning, docker-compose_rendered_bind_address — `docker compose config` renders without a warning, and it renders every port of `docker-compose.yaml` without a host address when `BIND_ADDRESS` is unset or empty, which Docker publishes on every IPv4 and IPv6 address, and with exactly the address that `BIND_ADDRESS` names when it is set.

## Image contract

- **F16** `tests/image-contract.sh` › no sh, no bash, no busybox, no perl — the image is headless.
- **F12, F19** `tests/config-contract.sh` › settings_default, settings_from_environment — `nginx -T` in the running container shows the defaults, and every value passed with `-e`.
- **F12, F19** `tests/config-contract.sh` › invalid_settings_fall_back, invalid_settings_not_injected — invalid values are replaced by the default, named in a warning, and never reach the configuration.
- **F21** `tests/config-contract.sh` › robots_tag_default, robots_tag_from_environment, robots_tag_empty — the template of `mwaeckerlin/nginx` renders `add_header X-Robots-Tag "noindex, nofollow" always;` without `X_ROBOTS_TAG`, the value passed with `-e`, and `""` for an empty value.
- **F21** `tests/config-contract.sh` › invalid_robots_tag_falls_back, invalid_settings_not_injected — `X_ROBOTS_TAG` with a quote and a second `add_header` is replaced by `noindex, nofollow`, named in a warning, and never reaches the configuration.
- **F22** `tests/config-contract.sh` › oidc_auth_rendered — an `OIDC_AUTH` entry renders `auth_request`, the sign-in redirect, the user headers from the oauth2-proxy and the `/oauth2/` locations, with groups as `allowed_groups` and an `https://` oauth2-proxy.
- **F22** `tests/config-contract.sh` › oidc_auth_invalid_ignored, oidc_auth_invalid_not_injected — an entry with `;` or `..` in its host, without a port, with the port 99999, with a quote in its groups, or with a second oauth2-proxy for a host is named in a warning and never reaches the configuration, while the valid entries beside them take effect.
- **F22** `tests/config-contract.sh` › oidc_auth_off_exempts_base_path — with `example.org/alert off`, `/` asks the oauth2-proxy, `/alert` and `/alert/` remove the user headers without asking.
- **F1, F22** `tests/config-contract.sh` › base_path_without_slash — `location = /alert` and `location = /app` carry exactly the directives of `location /alert/` and `location /app/`, the exempted one removes the headers and cookies, the protected one asks the oauth2-proxy; no prefix location without the slash exists, so `/alertx` takes the rule of the host, and the host root gets no exact location.
- **F22** `tests/config-contract.sh` › oidc_auth_unused_entry_warned, oidc_auth_used_entry_not_warned — an entry that no forward rule reaches is named in a warning, `off` without a base path is refused, and a used entry is never named.
- **F22** `tests/config-contract.sh` › oidc_auth_refused_beside_basic_auth — a host named in `BASIC_AUTH` and `OIDC_AUTH` logs the refusal of the OIDC entry and keeps basic authentication alone.
- **F22, F23** `tests/config-contract.sh` › oidc_auth_absent_changes_nothing — without `OIDC_AUTH`, and with only an invalid entry, the configuration carries no OIDC directive and no header removal.
- **F1** `tests/config-contract.sh` › dot_segments_refused — every generated server answers a path with a dot segment, between `/` or `\` and `/`, `\`, `;`, `?` or the end, also percent encoded, with 400.
- **F22** `tests/config-contract.sh` › oidc_auth_oauth2_forward_refused, oidc_auth_oauth2_redirect_refused — a forward and a redirect rule for `example.org/oauth2` of a host with an entry are named in a warning; one `/oauth2/` location and no rewrite of `/oauth2` stay, so nginx starts and the sign-in works.
- **F23** `tests/config-contract.sh` › oidc_auth_cookie_removed_on_every_host, oidc_auth_cookie_name — with OIDC in use, `/`, the exempted `/alert` and `/alert/` and the host without an entry all forward the Cookie header without the oauth2-proxy cookies; `OIDC_AUTH_COOKIE_NAME=_my_session` names them, and `x|.*` falls back to `_oauth2_proxy` with a warning.
- **F23** `tests/config-contract.sh` › oidc_auth_user_headers_and_cookie_removed, oidc_auth_cookie_removed_on_every_location — the client copies of `X-Forwarded-User`, `X-Forwarded-Preferred-Username`, `X-Auth-Request-Preferred-Username` and `Remote-User` are removed, and `/`, the exempted `/alert` and `/alert/` all forward the Cookie header without the oauth2-proxy cookies.
- **F23** `tests/config-contract.sh` › oidc_auth_exempt_path_always_strips — with `OIDC_AUTH_STRIP_HEADERS=off` the exempted `/alert` and `/alert/` of an OIDC host remove the user headers, a host without an entry passes them.
- **F23** `tests/config-contract.sh` › oidc_auth_rendered, oidc_auth_strip_headers_off, oidc_auth_strip_headers_invalid — with `OIDC_AUTH` set, a host without an entry removes the three headers, `OIDC_AUTH_STRIP_HEADERS=off` keeps them there while the OIDC host still sets them, and `maybe` falls back to `on` with a warning.

## Workflow contract

- **F17** `tests/pipeline-contract.sh` › test_reads_built_image — no npm script named `test` or `test:*`, no pre or post script and no script they call with `npm run` builds an image, so the test step of the pipeline tests the image of its build step (regression: `npm run build` inside `test:image` built the image a second time and resolved its parent images again).
- **F17** `tests/workflow-contract.sh` of `mwaeckerlin/scratch` — the reusable workflow selects exactly the images a repository publishes; this repository calls it from `.github/workflows/docker.yml`.
