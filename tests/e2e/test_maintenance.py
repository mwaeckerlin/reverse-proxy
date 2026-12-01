"""Maintenance / error behaviour when a backend is unreachable or unknown."""
from conftest import get


def test_unreachable_backend_returns_maintenance_502():
    # 'doesnotrun' has no listening web server, so the proxy must answer with
    # its 502 maintenance page instead of failing the connection.
    r = get("doesnotrun", "/")
    assert r.status_code == 502


def test_maintenance_page_for_a_language_without_its_own_page():
    # the image carries the page in English and German; a French browser gets
    # the English one, never a 404
    r = get("doesnotrun", "/", headers={"Accept-Language": "fr-CH,fr;q=0.9"})
    assert r.status_code == 502
    assert "<h1>Service unavailable</h1>" in r.text
    german = get("doesnotrun", "/", headers={"Accept-Language": "de-CH,de;q=0.9"})
    assert german.status_code == 502
    # the page declares UTF-8 in its meta tag, the Content-Type header names no
    # charset, and requests would read the body as ISO-8859-1
    assert "<h1>Dienst nicht verfügbar</h1>" in german.content.decode("utf-8")


def test_unknown_host_is_not_forwarded():
    # A Host that is not configured must never be proxied to a backend.
    r = get("unconfigured.example", "/")
    assert r.status_code in (404, 502, 444)
    assert "LOCALSERVER-OK" not in r.text
    assert "DEMO-OK" not in r.text
