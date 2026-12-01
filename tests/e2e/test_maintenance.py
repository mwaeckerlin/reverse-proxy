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
    assert "<h1>Dienst nicht verfügbar</h1>" in german.content.decode("utf-8")


def test_maintenance_page_names_its_charset():
    # a client that reads no meta tag, such as curl or requests, decodes the
    # page by the Content-Type header alone
    for language in ("de-CH,de;q=0.9", "fr-CH,fr;q=0.9"):
        r = get("doesnotrun", "/", headers={"Accept-Language": language})
        assert r.status_code == 502
        assert r.headers["Content-Type"].replace(" ", "").lower() == "text/html;charset=utf-8", language
    assert "<h1>Dienst nicht verfügbar</h1>" in get(
        "doesnotrun", "/", headers={"Accept-Language": "de-CH,de;q=0.9"}).text


def test_unknown_host_is_not_forwarded():
    # A Host that is not configured must never be proxied to a backend.
    r = get("unconfigured.example", "/")
    assert r.status_code in (404, 502, 444)
    assert "LOCALSERVER-OK" not in r.text
    assert "DEMO-OK" not in r.text
