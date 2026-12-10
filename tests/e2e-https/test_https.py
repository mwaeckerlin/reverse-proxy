"""The reverse-proxy serves HTTPS with a real certificate obtained by
mwaeckerlin/letsencrypt from the local Pebble ACME test server, and switches the
domain from HTTP to HTTPS once the certificate appears (certificate watch).
The second proxy takes PROXY protocol connections on 18080 and 18443.
"""
import json
import socket
import ssl
from urllib.parse import urlparse

import pytest

from conftest import DOMAIN, HSTS_URL, https_get, http_get, peer_certificate_der, wait_until
from proxy_header import ProxyHTTPConnection, ProxyHTTPSConnection, request, v1, v2

from cryptography import x509
from cryptography.x509.oid import ExtensionOID, NameOID

HSTS_HOST = urlparse(HSTS_URL).hostname


def _https_ok():
    r = https_get("/")
    return r if r.status_code == 200 and "BACKEND-OK" in r.text else None


def test_https_serves_backend_after_certificate_issued():
    # The certificate is issued asynchronously; the proxy's certificate watch
    # reloads nginx and HTTPS starts serving the forwarded backend.
    r = wait_until(_https_ok)
    assert r is not None, "HTTPS did not start serving the backend in time"
    assert "BACKEND-OK" in r.text


def test_http_redirects_to_https_once_secured():
    # Before the certificate exists the domain is served over plain HTTP; once
    # secured, HTTP permanently points at HTTPS. Wait for that switch.
    def redirects():
        r = http_get("/")
        loc = r.headers.get("Location", "")
        return r.status_code == 302 and loc.startswith("https://" + DOMAIN)
    assert wait_until(redirects), "HTTP did not switch to redirecting to HTTPS"


def test_https_presents_the_issued_certificate():
    # Make sure HTTPS is up first.
    assert wait_until(_https_ok) is not None
    cert = x509.load_der_x509_certificate(peer_certificate_der())
    san = cert.extensions.get_extension_for_oid(
        ExtensionOID.SUBJECT_ALTERNATIVE_NAME
    ).value.get_values_for_type(x509.DNSName)
    assert DOMAIN in san
    issuer_cn = cert.issuer.get_attributes_for_oid(NameOID.COMMON_NAME)
    assert issuer_cn and "Pebble" in issuer_cn[0].value


def test_https_sets_hsts_header():
    # One year, the recommended minimum (and the preload requirement).
    assert wait_until(_https_ok) is not None
    r = https_get("/")
    assert r.headers.get("Strict-Transport-Security") == "max-age=31536000"


def test_https_sets_hsts_header_on_own_responses():
    # The ACME challenge is answered by the proxy itself, with the server-level header.
    assert wait_until(_https_ok) is not None
    r = https_get("/.well-known/acme-challenge/nothing")
    assert r.headers.get("Strict-Transport-Security") == "max-age=31536000"


def _hsts_proxy_ok():
    r = https_get("/", base=HSTS_URL)
    return r if r.status_code == 200 and "BACKEND-OK" in r.text else None


def test_hsts_max_age_from_environment():
    # reverse-proxy-hsts runs with HSTS_MAX_AGE=600, on forwarded and own responses.
    r = wait_until(_hsts_proxy_ok)
    assert r is not None, "HTTPS of hsts.example.com did not start in time"
    assert r.headers.get("Strict-Transport-Security") == "max-age=600"
    own = https_get("/.well-known/acme-challenge/nothing", base=HSTS_URL)
    assert own.headers.get("Strict-Transport-Security") == "max-age=600"


def test_proxy_protocol_over_https_sets_the_client_address():
    # reverse-proxy-hsts runs with PROXY_PROTOCOL=yes; once its certificate is
    # served, 18443 takes TLS after a PROXY header v1 or v2
    assert wait_until(_hsts_proxy_ok) is not None
    for header, client in ((v1("203.0.113.7"), "203.0.113.7"), (v2("198.51.100.9"), "198.51.100.9"),
                           (v2("2001:db8::7"), "2001:db8::7")):
        response, _ = request(ProxyHTTPSConnection(HSTS_HOST, 18443, header), HSTS_HOST, "/headers/")
        assert response.status == 200, response.body[:300]
        headers = json.loads(response.body)["headers"]
        assert headers["x-real-ip"] == client
        assert headers["x-forwarded-for"] == client
        assert headers["x-forwarded-proto"] == "https"
        assert response.getheader("Strict-Transport-Security") == "max-age=600"


def test_https_proxy_port_refuses_a_connection_without_header():
    assert wait_until(_hsts_proxy_ok) is not None
    context = ssl._create_unverified_context()
    with pytest.raises(OSError) as refused:
        with socket.create_connection((HSTS_HOST, 18443), timeout=10) as sock:
            context.wrap_socket(sock, server_hostname=HSTS_HOST)
    # the port is open and closes the connection, it does not refuse it
    assert not isinstance(refused.value, ConnectionRefusedError)


def test_http_proxy_port_redirects_to_https():
    assert wait_until(_hsts_proxy_ok) is not None
    response, _ = request(ProxyHTTPConnection(HSTS_HOST, 18080, v1("203.0.113.7")), HSTS_HOST)
    assert response.status == 302
    assert response.getheader("Location") == f"https://{HSTS_HOST}/"


def test_www_over_http_redirects_to_https():
    # www must redirect to the bare host over HTTPS once the domain is secured.
    def redirects():
        r = http_get("/", headers={"Host": "www." + DOMAIN})
        loc = r.headers.get("Location", "")
        return r.status_code == 302 and loc.startswith("https://" + DOMAIN)
    assert wait_until(redirects), "www did not redirect to HTTPS"
