"""Shared fixtures of the OIDC e2e suite.

The browser reaches the proxy by the host names of its rules (network aliases
of the proxy services) and Authentik by its service name, so the issuer the
oauth2-proxy discovers is the one the browser signs in at.
"""
import base64
import http.client
import json
import os
import re
import socket
import ssl
import time
import urllib.error
import urllib.parse
import urllib.request

import pytest
from playwright.sync_api import Page, expect

AUTHENTIK = "http://authentik:9000"
ISSUER = f"{AUTHENTIK}/application/o/reverse-proxy/"
END_SESSION = f"{ISSUER}end-session/"
PROTECTED = "http://protected:8080"
GROUPWALL = "http://groupwall:8080"
BASICONLY = "http://basiconly:8080"
OPEN = "http://open:8080"
BOTH = "http://both:8080"
NOPROXY = "http://noproxy:8080"
SECURE = "https://secure:8443"
PASSOPEN = "http://passopen:8080"
PASSPROTECTED = "http://passprotected:8080"

USER_PASSWORD = os.environ["RP_USER_PASSWORD"]
BASIC_PASSWORD = os.environ["RP_BASIC_PASSWORD"]

# Authentik migrates its database at the first start and the worker applies the
# blueprint after it; the oauth2-proxy starts once the provider exists.
STARTUP_BOUND = 900


def raw_get(base: str, path: str, headers=None):
    """GET with the path sent exactly as given, dot segments and encodings
    included; returns status, lower-cased response headers and body."""
    return raw_request("GET", base, path, headers)


def raw_request(method: str, base: str, path: str, headers=None, body: bytes = None):
    """A request with the path sent exactly as given and an optional body;
    returns status, lower-cased response headers and body."""
    url = urllib.parse.urlsplit(base)
    if url.scheme == "https":
        # the certificate of the host secure is self-signed for this stack
        connection = http.client.HTTPSConnection(url.hostname, url.port, timeout=30,
                                                 context=ssl._create_unverified_context())
    else:
        connection = http.client.HTTPConnection(url.hostname, url.port, timeout=30)
    connection.putrequest(method, path, skip_accept_encoding=True)
    for name, value in (headers or {}).items():
        connection.putheader(name, value)
    if body is not None:
        connection.putheader("Content-Length", str(len(body)))
    connection.endheaders(body)
    response = connection.getresponse()
    result = (response.status, {k.lower(): v for k, v in response.getheaders()},
              response.read().decode(errors="replace"))
    connection.close()
    return result


def raw_websocket(base: str, path: str, headers: dict, message: str) -> dict:
    """A WebSocket handshake with the given request headers, one text message
    sent and the JSON answer of the echo backend returned."""
    url = urllib.parse.urlsplit(base)
    key = base64.b64encode(os.urandom(16)).decode()
    lines = [f"GET {path} HTTP/1.1", f"Host: {url.netloc}", "Upgrade: websocket",
             "Connection: Upgrade", f"Sec-WebSocket-Key: {key}", "Sec-WebSocket-Version: 13"]
    lines += [f"{name}: {value}" for name, value in headers.items()]
    with socket.create_connection((url.hostname, url.port), timeout=30) as sock:
        sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        reply = b""
        while b"\r\n\r\n" not in reply:
            reply += sock.recv(4096)
        head, rest = reply.split(b"\r\n\r\n", 1)
        assert head.startswith(b"HTTP/1.1 101"), head.decode(errors="replace")
        data, mask = message.encode(), os.urandom(4)
        sock.sendall(bytes([0x81, 0x80 | len(data)]) + mask +
                     bytes(b ^ mask[i % 4] for i, b in enumerate(data)))
        while len(rest) < 2 or len(rest) < 2 + rest[1]:
            rest += sock.recv(4096)
        return json.loads(rest[2:2 + rest[1]].decode())


def _status(url: str) -> int:
    request = urllib.request.Request(url, method="GET")
    opener = urllib.request.build_opener(NoRedirect)
    # every answer is closed: Python 3.15 reports an answer or HTTPError left open as an unraisable ResourceWarning
    try:
        with opener.open(request, timeout=10) as answer:
            return answer.status
    except urllib.error.HTTPError as error:
        with error:
            return error.code


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def _wait(url: str, accept, deadline: float) -> None:
    last = None
    while time.time() < deadline:
        try:
            status = _status(url)
            if accept(status):
                return
            last = f"status {status}"
        except OSError as error:
            last = error
        time.sleep(2)
    raise TimeoutError(f"{url} not ready within {STARTUP_BOUND}s: {last}")


@pytest.fixture(scope="session", autouse=True)
def stack_ready():
    deadline = time.time() + STARTUP_BOUND
    _wait(f"{ISSUER}.well-known/openid-configuration", lambda s: s == 200, deadline)
    _wait("http://oauth2-proxy:4180/ping", lambda s: s == 200, deadline)
    _wait("http://oauth2-proxy-tls:4180/ping", lambda s: s == 200, deadline)
    for base in (PROTECTED, PASSOPEN):
        _wait(f"{base}/", lambda s: s < 500, deadline)


@pytest.fixture(autouse=True)
def page_timeout(page: Page):
    # an Authentik page renders its flow with several API calls
    page.set_default_timeout(60_000)
    expect.set_options(timeout=60_000)
    yield


AT_AUTHENTIK = re.compile("^" + re.escape(AUTHENTIK) + "/")


def sign_in(page: Page, url: str, username: str, back: str = None) -> None:
    """Open url, sign in at Authentik as username and wait until the browser is
    back at back, by default url."""
    page.goto(url)
    expect(page).to_have_url(AT_AUTHENTIK)
    uid = page.locator('input[name="uidField"]')
    uid.fill(username)
    uid.press("Enter")
    password = page.locator('ak-stage-password input[type="password"]')
    password.fill(USER_PASSWORD)
    password.press("Enter")
    page.wait_for_url(back or url)
