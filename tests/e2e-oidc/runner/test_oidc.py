"""OIDC forward-auth through the oauth2-proxy, next to basic authentication and
hosts without authentication on the same proxy.

revproxy-oidc protects protected and groupwall (group rp-admins) with OIDC,
exempts protected/alert, forwards the base path protected/app under the entry of
protected, serves secure over HTTPS, protects basiconly with basic
authentication, leaves open without authentication, and names both in
BASIC_AUTH and OIDC_AUTH. revproxy-oidc-pass passes the client's user headers
on hosts without OIDC. rp-user is in rp-users, rp-admin in rp-users and
rp-admins. The echo backend answers with the headers it receives.
"""
import json

from playwright.sync_api import Browser, Page, expect

from conftest import (AT_AUTHENTIK, BASIC_PASSWORD, BASICONLY, BOTH, END_SESSION,
                      GROUPWALL, NOPROXY, OPEN, PASSOPEN, PASSPROTECTED, PROTECTED,
                      SECURE, raw_get, raw_request, raw_websocket, sign_in)

# the three headers the proxy sets from the answer of the oauth2-proxy
AUTH_HEADERS = ("x-auth-request-user", "x-auth-request-email", "x-auth-request-groups")
# headers by which a backend could take the user; the proxy never passes a client copy
OTHER_USER_HEADERS = ("x-auth-request-preferred-username", "x-auth-request-access-token",
                      "x-forwarded-user", "x-forwarded-email", "x-forwarded-groups",
                      "x-forwarded-preferred-username", "remote-user")
FORGED = {"X-Auth-Request-User": "rp-admin", "X-Auth-Request-Email": "rp-admin@example.org",
          "X-Auth-Request-Groups": "rp-admins", "X-Auth-Request-Preferred-Username": "rp-admin",
          "X-Auth-Request-Access-Token": "forged", "X-Forwarded-User": "rp-admin",
          "X-Forwarded-Email": "rp-admin@example.org", "X-Forwarded-Groups": "rp-admins",
          "X-Forwarded-Preferred-Username": "rp-admin", "Remote-User": "rp-admin"}


def received(page: Page, url: str, headers=None) -> dict:
    """The request headers the echo backend got for url, sent with the cookies of page."""
    response = page.request.get(url, headers=headers or {}, max_redirects=0)
    assert response.status == 200, f"{url}: {response.status}"
    return response.json()["headers"]


def no_user_headers(headers: dict) -> list:
    return [h for h in AUTH_HEADERS + OTHER_USER_HEADERS if h in headers]


def session_cookies(page: Page, url: str) -> str:
    return "; ".join(f"{c['name']}={c['value']}" for c in page.context.cookies(url))


def test_anonymous_request_goes_to_authentik(page: Page):
    response = page.request.get(f"{PROTECTED}/private", max_redirects=0)
    assert response.status == 302
    assert response.headers["location"].startswith(
        "http://authentik:9000/application/o/authorize/")
    page.goto(f"{PROTECTED}/private")
    expect(page).to_have_url(AT_AUTHENTIK)
    expect(page.locator('input[name="uidField"]')).to_be_visible()


def test_sign_in_returns_to_the_page_with_the_user_headers(page: Page):
    sign_in(page, f"{PROTECTED}/hello?a=1&b=2", "rp-user")
    headers = received(page, f"{PROTECTED}/hello")
    assert headers["x-auth-request-user"] == "rp-user"
    assert headers["x-auth-request-email"] == "rp-user@example.org"
    assert headers["x-auth-request-groups"].split(",") == ["rp-users"]


def test_user_outside_the_allowed_group_is_refused(page: Page):
    sign_in(page, f"{GROUPWALL}/", "rp-user")
    refused = page.request.get(f"{GROUPWALL}/", max_redirects=0)
    assert refused.status == 403
    assert "<h1>Access denied</h1>" in refused.text()


def test_member_of_the_allowed_group_passes(page: Page):
    sign_in(page, f"{GROUPWALL}/", "rp-admin")
    headers = received(page, f"{GROUPWALL}/")
    assert headers["x-auth-request-user"] == "rp-admin"
    assert "rp-admins" in headers["x-auth-request-groups"].split(",")


def test_sign_out_ends_the_session(page: Page):
    sign_in(page, f"{PROTECTED}/", "rp-user")
    assert received(page, f"{PROTECTED}/")["x-auth-request-user"] == "rp-user"
    page.goto(f"{PROTECTED}/oauth2/sign_out?rd={END_SESSION}")
    page.get_by_role("link", name="Log out of authentik", exact=True).click()
    expect(page.locator('input[name="uidField"]')).to_be_visible()
    after = page.request.get(f"{PROTECTED}/", max_redirects=0)
    assert after.status == 302
    page.goto(f"{PROTECTED}/")
    expect(page).to_have_url(AT_AUTHENTIK)
    expect(page.locator('input[name="uidField"]')).to_be_visible()


def test_no_redirect_to_a_foreign_site(browser: Browser):
    for start in ("/oauth2/start?rd=https://evil.example/", "//evil.example/"):
        context = browser.new_context()
        page = context.new_page()
        sign_in(page, f"{PROTECTED}{start}", "rp-user", back=f"{PROTECTED}/")
        context.close()
    status, headers, _ = raw_get(PROTECTED, "/oauth2/sign_out?rd=https://evil.example/")
    assert status == 302 and "evil.example" not in headers["location"]
    status, headers, _ = raw_get(PROTECTED, "//evil.example/")
    assert status == 302 and headers["location"].startswith("http://authentik:9000/")


def test_dot_segments_never_reach_another_rule(page: Page):
    for path in ("/session/../alert/x", "/session/%2e%2e/alert/x", "/session%2F..%2Falert/x", "/alert/../x",
                 "/x/./alert/y", "/x/%2E%2E/alert/y", "/alert/..\\session", "/alert/%2e%2e%5csession",
                 "/alert/..;/session", "/alert/..%3b/session"):
        status, _, _ = raw_get(PROTECTED, path)
        assert status == 400, path
    for base in (SECURE, OPEN):
        status, _, _ = raw_get(base, "/alert/../x")
        assert status == 400, base
    status, headers, _ = raw_get(PROTECTED, "/alertx")
    assert status == 302 and headers["location"].startswith("http://authentik:9000/")
    status, _, body = raw_get(PROTECTED, "/alert")
    assert status == 200 and json.loads(body)["path"] == "/alert"
    status, _, body = raw_get(PROTECTED, "/alert/a...b/.well-known")
    assert status == 200 and json.loads(body)["path"] == "/alert/a...b/.well-known"


def test_paths_with_dots_but_no_dot_segment_pass(page: Page):
    for path in ("/alert/x?next=/../y", "/.well-known/webfinger", "/a..b"):
        status, _, body = raw_get(OPEN, path)
        assert status == 200 and json.loads(body)["path"] == path, path
        for base in (PROTECTED, SECURE):
            status, headers, body = raw_get(base, path)
            if base == PROTECTED and path.startswith("/alert/"):
                # the exempted path of protected reaches the backend
                assert status == 200 and json.loads(body)["path"] == path, (base, path)
            else:
                assert status == 302, (base, path, status)
                assert headers["location"].startswith(
                    "http://authentik:9000/application/o/authorize/"), (base, path, headers["location"])


def test_forged_user_headers_never_reach_the_backend(page: Page):
    sign_in(page, f"{PROTECTED}/", "rp-user")
    headers = received(page, f"{PROTECTED}/", FORGED)
    assert headers["x-auth-request-user"] == "rp-user"
    assert headers["x-auth-request-email"] == "rp-user@example.org"
    assert "rp-admins" not in headers["x-auth-request-groups"].split(",")
    assert not [h for h in OTHER_USER_HEADERS if h in headers]
    lower = received(page, f"{PROTECTED}/", {k.lower(): v for k, v in FORGED.items()})
    assert lower["x-auth-request-user"] == "rp-user"
    cookie = session_cookies(page, PROTECTED)
    status, _, body = raw_get(PROTECTED, "/", {"Cookie": cookie, "X_Auth_Request_User": "rp-admin"})
    underscore = json.loads(body)["headers"]
    assert status == 200 and underscore["x-auth-request-user"] == "rp-user"
    assert "x_auth_request_user" not in underscore
    assert not no_user_headers(received(page, f"{OPEN}/", FORGED))
    status, _, body = raw_get(OPEN, "/", {"X_Auth_Request_User": "rp-admin"})
    assert status == 200 and "rp-admin" not in body


def backend_cookie(base: str, path: str, cookie: str):
    status, _, body = raw_get(base, path, {"Cookie": cookie})
    assert status == 200, (base, path, status)
    return json.loads(body)["headers"].get("cookie")


def test_session_cookie_never_reaches_the_backend(page: Page):
    sign_in(page, f"{PROTECTED}/", "rp-user")
    page.context.add_cookies([{"name": "app", "value": "kept", "url": PROTECTED}])
    assert received(page, f"{PROTECTED}/")["cookie"] == "app=kept"
    for base, path in ((PROTECTED, "/alert/hook"), (OPEN, "/")):
        assert backend_cookie(base, path, "_oauth2_proxy=forged; app=kept; _oauth2_proxy_csrf=x") == "app=kept"
        assert backend_cookie(base, path, "app=kept; _oauth2_proxy=x") == "app=kept"
        assert backend_cookie(base, path, "a=1; _oauth2_proxy_1=x; b=2; _oauth2_proxy_2=y") == "a=1; b=2"
        assert backend_cookie(base, path, "_oauth2_proxy=x") is None
        # more cookies of the oauth2-proxy than the proxy removes one by one:
        # the backend gets no cookie at all
        assert backend_cookie(base, path, "_oauth2_proxy=1; _oauth2_proxy_1=2; _oauth2_proxy_2=3; "
                                          "_oauth2_proxy_3=4; _oauth2_proxy_csrf=5; app=kept") is None


def test_forged_headers_pass_unprotected_hosts_when_stripping_is_off(page: Page):
    headers = received(page, f"{PASSOPEN}/", FORGED)
    assert headers["x-auth-request-user"] == "rp-admin"
    anonymous = page.request.get(f"{PASSPROTECTED}/", headers=FORGED, max_redirects=0)
    assert anonymous.status == 302
    exempt = received(page, f"{PASSPROTECTED}/hook/x", FORGED)
    assert not no_user_headers(exempt)


WEBSOCKET = """async url => await new Promise(resolve => {
  const socket = new WebSocket(url);
  socket.onopen = () => socket.send('ping');
  socket.onmessage = event => resolve(event.data);
  socket.onerror = () => resolve('error');
})"""


def test_websocket_through_the_protected_host(page: Page, browser: Browser):
    sign_in(page, f"{PROTECTED}/", "rp-user")
    answer = json.loads(page.evaluate(WEBSOCKET, "ws://protected:8080/ws"))
    assert answer == {"user": "rp-user", "echo": "ping"}
    forged = raw_websocket(PROTECTED, "/ws", {"Cookie": session_cookies(page, PROTECTED),
                                              "X-Auth-Request-User": "rp-admin"}, "ping")
    assert forged == {"user": "rp-user", "echo": "ping"}
    anonymous = browser.new_context().new_page()
    anonymous.goto(f"{OPEN}/")
    assert anonymous.evaluate(WEBSOCKET, "ws://protected:8080/ws") == "error"
    anonymous.context.close()


def test_basic_auth_host_is_unchanged(browser: Browser):
    for url, realm in ((BASICONLY, "basiconly"), (BOTH, "both")):
        anonymous = browser.new_context().new_page()
        response = anonymous.goto(f"{url}/")
        assert response.status == 401
        assert response.headers["www-authenticate"] == f'Basic realm="{realm}"'
        anonymous.context.close()
        context = browser.new_context(http_credentials={"username": "tester", "password": BASIC_PASSWORD})
        page = context.new_page()
        assert page.goto(f"{url}/").status == 200
        assert page.url == f"{url}/"
        assert not no_user_headers(received(page, f"{url}/", FORGED))
        context.close()


def test_exempted_path_needs_no_sign_in_and_gets_no_user_headers(page: Page):
    response = page.request.get(f"{PROTECTED}/alert/hook", headers=FORGED, max_redirects=0)
    assert response.status == 200
    body = response.json()
    assert body["path"] == "/alert/hook"
    assert not no_user_headers(body["headers"])
    assert page.request.get(f"{PROTECTED}/other", max_redirects=0).status == 302


ALERT = b'{"receiver":"opencode","status":"firing","alerts":[{"labels":{"alertname":"Down"}}]}'


def test_post_to_the_exempted_base_path_without_slash_reaches_the_backend(page: Page):
    # Alertmanager and Grafana post to the base path and follow no 301
    status, _, body = raw_request("POST", PROTECTED, "/alert", {
        **FORGED, "Content-Type": "application/json", "Cookie": "_oauth2_proxy=forged; app=kept"}, ALERT)
    assert status == 200, status
    received_request = json.loads(body)
    assert received_request["method"] == "POST"
    assert received_request["path"] == "/alert"
    assert received_request["body"] == ALERT.decode()
    assert received_request["headers"]["cookie"] == "app=kept"
    assert not no_user_headers(received_request["headers"])
    status, _, body = raw_request("POST", PROTECTED, "/alert?source=grafana", None, ALERT)
    assert status == 200 and json.loads(body)["path"] == "/alert?source=grafana", status
    # /alertx is no path below /alert and stays protected by the entry of the host
    status, headers, _ = raw_request("POST", PROTECTED, "/alertx", None, ALERT)
    assert status == 302 and headers["location"].startswith("http://authentik:9000/"), status


def test_protected_base_path_without_slash_goes_to_sign_in(page: Page):
    for path in ("/app", "/app?x=1", "/app/"):
        status, headers, _ = raw_get(PROTECTED, path)
        assert status == 302, (path, status)
        assert headers["location"].startswith(
            "http://authentik:9000/application/o/authorize/"), (path, headers["location"])
    sign_in(page, f"{PROTECTED}/app", "rp-user")
    response = page.request.get(f"{PROTECTED}/app", max_redirects=0)
    assert response.status == 200
    assert response.json()["path"] == "/app"
    assert response.json()["headers"]["x-auth-request-user"] == "rp-user"


def test_sign_in_over_https_sets_a_secure_cookie(browser: Browser):
    context = browser.new_context(ignore_https_errors=True)
    page = context.new_page()
    start = page.request.get(f"{SECURE}/hello", max_redirects=0)
    assert start.status == 302
    assert "redirect_uri=https%3A%2F%2Fsecure%3A8443%2Foauth2%2Fcallback" in start.headers["location"]
    sign_in(page, f"{SECURE}/hello", "rp-user")
    sessions = [c for c in context.cookies(SECURE)
                if c["name"].startswith("_oauth2_proxy") and "csrf" not in c["name"]]
    assert sessions and all(c["secure"] and c["httpOnly"] and c["sameSite"] == "Lax" for c in sessions)
    response = page.request.get(f"{SECURE}/hello", headers=FORGED, max_redirects=0)
    assert response.status == 200
    headers = response.json()["headers"]
    assert headers["x-auth-request-user"] == "rp-user"
    assert not [h for h in OTHER_USER_HEADERS if h in headers]
    assert response.headers["strict-transport-security"].startswith("max-age=")
    context.close()


def test_unreachable_oauth2_proxy_shows_the_maintenance_page(page: Page):
    response = page.goto(f"{NOPROXY}/")
    assert response.status == 502
    expect(page).to_have_title("502 Bad Gateway")
    assert page.url == f"{NOPROXY}/"


def test_host_without_auth_is_unchanged(page: Page):
    response = page.goto(f"{OPEN}/plain?x=1")
    assert response.status == 200
    assert page.url == f"{OPEN}/plain?x=1"
    headers = received(page, f"{OPEN}/plain", FORGED)
    assert headers["host"] == "open"
    assert not no_user_headers(headers)
