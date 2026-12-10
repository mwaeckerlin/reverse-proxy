"""PROXY protocol: with PROXY_PROTOCOL=yes the proxy accepts on 18080 only
connections that open with a PROXY header v1 or v2. From a trusted network the
client address of the header reaches the backend in X-Real-IP and
X-Forwarded-For; 8080 stays as it was, and without the setting 18080 is closed.
FORWARDED_TRUSTED_NETWORKS takes the client address from X-Forwarded-For on
8080 only. run-e2e.sh checks the access log for the client addresses afterwards.
"""
import json
from urllib.parse import urlparse

import pytest

from conftest import PROXY_PROTOCOL_URL, REVPROXY_URL, UNTRUSTED_URL, get
from proxy_header import ProxyHTTPConnection, raw_exchange, request, v1, v2

PROXY_HOST = urlparse(PROXY_PROTOCOL_URL).hostname
UNTRUSTED_HOST = urlparse(UNTRUSTED_URL).hostname
DEFAULT_HOST = urlparse(REVPROXY_URL).hostname
PROXY_PORT = 18080


def through_proxy_port(header: bytes, host: str = PROXY_HOST, host_header: str = "whoami"):
    return request(ProxyHTTPConnection(host, PROXY_PORT, header), host_header)


def seen_by_backend(response) -> dict:
    assert response.status == 200, response.body[:300]
    return json.loads(response.body)["headers"]


def test_v1_header_sets_the_client_address():
    headers = seen_by_backend(through_proxy_port(v1("203.0.113.7"))[0])
    assert headers["x-real-ip"] == "203.0.113.7"
    assert headers["x-forwarded-for"] == "203.0.113.7"


def test_v2_header_sets_the_client_address():
    headers = seen_by_backend(through_proxy_port(v2("198.51.100.9"))[0])
    assert headers["x-real-ip"] == "198.51.100.9"
    assert headers["x-forwarded-for"] == "198.51.100.9"


def test_v2_header_with_an_ipv6_client():
    headers = seen_by_backend(through_proxy_port(v2("2001:db8::7"))[0])
    assert headers["x-real-ip"] == "2001:db8::7"
    assert headers["x-forwarded-for"] == "2001:db8::7"


def test_proxy_port_refuses_a_connection_without_header():
    answer = raw_exchange(PROXY_HOST, PROXY_PORT,
                          b"GET / HTTP/1.1\r\nHost: whoami\r\nConnection: close\r\n\r\n")
    assert answer == b"", answer[:200]


def test_existing_port_serves_without_header():
    response, local = request(ProxyHTTPConnection(PROXY_HOST, 8080, b""), "whoami")
    headers = seen_by_backend(response)
    assert headers["x-real-ip"] == local
    assert headers["x-forwarded-for"] == local


def test_existing_port_reads_no_proxy_header():
    answer = raw_exchange(PROXY_HOST, 8080, v1("203.0.113.8")
                          + b"GET / HTTP/1.1\r\nHost: whoami\r\nConnection: close\r\n\r\n")
    assert answer.startswith(b"HTTP/1.1 400 "), answer[:200]


def test_unknown_host_gets_the_not_found_page_on_the_proxy_port():
    on_proxy_port, _ = through_proxy_port(v1("203.0.113.7"), host_header="unknown.example")
    on_existing_port = get("unknown.example", base=PROXY_PROTOCOL_URL)
    assert on_proxy_port.status == on_existing_port.status_code == 404
    assert on_proxy_port.body == on_existing_port.content
    assert on_proxy_port.getheader("X-Robots-Tag") == on_existing_port.headers["X-Robots-Tag"]


def test_www_redirect_on_the_proxy_port():
    response, _ = through_proxy_port(v2("203.0.113.7"), host_header="www.whoami")
    assert response.status == 302
    assert response.getheader("Location") == "http://whoami/"


def test_proxy_port_closed_without_the_setting():
    with pytest.raises(ConnectionRefusedError):
        raw_exchange(DEFAULT_HOST, PROXY_PORT, v1("203.0.113.7"))


def test_untrusted_source_keeps_its_own_address():
    response, local = through_proxy_port(v1("203.0.113.99"), host=UNTRUSTED_HOST)
    headers = seen_by_backend(response)
    assert headers["x-real-ip"] == local
    assert headers["x-forwarded-for"] == local


# FORWARDED_TRUSTED_NETWORKS of mwaeckerlin/nginx: revproxy-proxy-untrusted
# trusts the private networks for X-Forwarded-For on 8080, revproxy-proxy-protocol
# leaves the setting empty

def test_forwarded_header_ignored_by_default():
    response, local = request(ProxyHTTPConnection(PROXY_HOST, 8080, b""), "whoami",
                              headers={"X-Forwarded-For": "203.0.113.23"})
    headers = seen_by_backend(response)
    assert headers["x-real-ip"] == local
    assert headers["x-forwarded-for"] == f"203.0.113.23, {local}"


def test_forwarded_header_from_a_trusted_proxy():
    response, _ = request(ProxyHTTPConnection(UNTRUSTED_HOST, 8080, b""), "whoami",
                          headers={"X-Forwarded-For": "203.0.113.21"})
    headers = seen_by_backend(response)
    assert headers["x-real-ip"] == "203.0.113.21"
    assert headers["x-forwarded-for"].split(", ")[0] == "203.0.113.21"


def test_proxy_port_ignores_the_forwarded_trust():
    # the runner is trusted for X-Forwarded-For, but not for the PROXY header
    response, local = request(ProxyHTTPConnection(UNTRUSTED_HOST, PROXY_PORT, v1("203.0.113.99")),
                              "whoami", headers={"X-Forwarded-For": "203.0.113.22"})
    headers = seen_by_backend(response)
    assert headers["x-real-ip"] == local
