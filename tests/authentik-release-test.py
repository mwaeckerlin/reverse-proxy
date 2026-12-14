#!/usr/bin/env python3
"""Checks tests/authentik-release.py against a server on 127.0.0.1 that records the headers it receives.

The token goes over https to GITHUB only and never to the target of a redirect; the newest published, final release
tagged version/X.Y.Z wins; every failure names its cause and the address. The cases that need GITHUB load the script
with GITHUB set to 127.0.0.1 and, where the case needs it, TOKEN_SCHEME set to http, the scheme of the local server.
No case reaches GitHub.

Usage: python3 tests/authentik-release-test.py --list
       python3 tests/authentik-release-test.py <case>
"""
import contextlib
import http.server
import importlib.util
import io
import json
import os
import socket
import subprocess
import sys
import threading
from pathlib import Path

SCRIPT = Path(__file__).with_name("authentik-release.py")
TOKEN = "probe-token"
PROXIES = ("http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY")
TOKENS = ("GITHUB_TOKEN", "GH_TOKEN")


def release(tag, draft=False, prerelease=False):
    return {"tag_name": tag, "draft": draft, "prerelease": prerelease}


# 2026.10.1 is the highest final release, above 2026.9.3 by number and below it as text
RELEASES = [
    release("version/2026.9.3"),
    release("version/2026.10.1"),
    release("version/2026.10.0"),
    release("version/2026.12.0", prerelease=True),
    release("version/2026.11.0-rc1", prerelease=True),
    release("version/2027.1.0", draft=True),
    release("v2030.1.1"),
    release("version/2029.1"),
    release("version/٢٠٢٨.1.1"),
    release(None),
    # without the draft and prerelease fields a release counts as neither published nor final
    {"tag_name": "version/2031.1.1"},
]
NEWEST = "2026.10.1"


class Recorder(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.requests.append((self.path, self.headers.get("Authorization")))
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{self.server.server_port}/releases")
            self.end_headers()
            return
        if self.path.startswith("/status/"):
            self.send_response(int(self.path.rpartition("/")[2]))
            self.end_headers()
            return
        if self.path == "/truncated":
            self.send_response(200)
            self.send_header("Content-Length", "1000")
            self.end_headers()
            self.wfile.write(b'[{"tag_n')
            return
        bodies = {"/releases": json.dumps(RELEASES), "/prereleases": json.dumps([release("version/2027.1.0", prerelease=True)]),
                  "/garbage": "<html>maintenance</html>"}
        body = bodies.get(self.path)
        if body is None:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body.encode())

    def log_message(self, *arguments):
        pass


@contextlib.contextmanager
def server():
    instance = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Recorder)
    instance.requests = []
    thread = threading.Thread(target=instance.serve_forever, daemon=True)
    thread.start()
    try:
        yield instance
    finally:
        instance.shutdown()
        instance.server_close()


def environment(**values):
    """The environment of a run: no proxy, no token of the caller, and the given values."""
    result = {name: value for name, value in os.environ.items() if name not in PROXIES + TOKENS}
    result.update(values)
    return result


def run(**values):
    """The script as a program; returns (status, stdout, stderr)."""
    done = subprocess.run([sys.executable, str(SCRIPT)], env=environment(**values), capture_output=True, text=True,
                          timeout=60)
    return done.returncode, done.stdout.strip(), done.stderr.strip()


def load(scheme="http", github="127.0.0.1"):
    """The script as a module whose token goes over <scheme> to <github>."""
    spec = importlib.util.spec_from_file_location("authentik_release", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    expect(module.TOKEN_SCHEME == "https", f"the script sends the token over {module.TOKEN_SCHEME}, not only over https")
    expect(module.GITHUB == "api.github.com", f"the script sends the token to {module.GITHUB}, not only to api.github.com")
    module.TOKEN_SCHEME = scheme
    module.GITHUB = github
    return module


def call(module, **values):
    """main() of a loaded script in this process; returns (status, stdout, stderr)."""
    saved = dict(os.environ)
    os.environ.clear()
    os.environ.update(environment(**values))
    stdout, stderr = io.StringIO(), io.StringIO()
    status = 0
    try:
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            module.main()
    except SystemExit as end:
        status = 0 if end.code is None else 1
        if isinstance(end.code, str):
            stderr.write(end.code)
    finally:
        os.environ.clear()
        os.environ.update(saved)
    return status, stdout.getvalue().strip(), stderr.getvalue().strip()


def expect(condition, detail):
    if not condition:
        raise AssertionError(detail)


def _green(local, status, out, err, requests):
    expect(status == 0 and out == NEWEST, f"exit {status}, printed {out!r}: {err}")
    expect(local.requests == requests, f"requests {local.requests}")


def token_never_reaches_another_host():
    with server() as local:
        # the scheme check passes for http here, so only the host check keeps the token back
        status, out, err = call(load(github="api.github.com"),
                                AUTHENTIK_RELEASES=f"http://127.0.0.1:{local.server_port}/releases", GITHUB_TOKEN=TOKEN)
        _green(local, status, out, err, [("/releases", None)])


def token_never_travels_over_http_to_github():
    with server() as local:
        status, out, err = call(load(scheme="https"), AUTHENTIK_RELEASES=f"http://127.0.0.1:{local.server_port}/releases",
                                GH_TOKEN=TOKEN)
        _green(local, status, out, err, [("/releases", None)])


def token_reaches_github_and_never_the_target_of_a_redirect():
    with server() as local:
        status, out, err = call(load(), AUTHENTIK_RELEASES=f"http://127.0.0.1:{local.server_port}/redirect",
                                GITHUB_TOKEN=TOKEN)
        _green(local, status, out, err, [("/redirect", f"Bearer {TOKEN}"), ("/releases", None)])


def no_token_sends_no_authorization():
    with server() as local:
        status, out, err = call(load(), AUTHENTIK_RELEASES=f"http://127.0.0.1:{local.server_port}/releases")
        _green(local, status, out, err, [("/releases", None)])


def newest_final_release_wins_over_drafts_pre_releases_and_other_tags():
    with server() as local:
        status, out, err = run(AUTHENTIK_RELEASES=f"http://127.0.0.1:{local.server_port}/releases")
        _green(local, status, out, err, [("/releases", None)])


def _refused(path, words, absent=(), runner=run, **values):
    """The script ends red on <path> of the local server, names the address and <words>, and none of <absent>."""
    with server() as local:
        url = f"http://127.0.0.1:{local.server_port}{path}"
        status, out, err = runner(AUTHENTIK_RELEASES=url, **values)
        expect(status != 0 and out == "", f"exit {status}, printed {out!r}")
        for word in (url,) + words:
            expect(word in err, f"{word!r} missing in {err!r}")
        for word in absent:
            expect(word not in err, f"{word!r} in {err!r}")


def only_pre_releases_name_no_version():
    _refused("/prereleases", ("no release at",))


def http_status_is_named():
    _refused("/status/500", ("HTTP 500",))
    # a refusal of another host than GITHUB is not a rate limit of the GitHub API
    _refused("/status/403", ("HTTP 403",), absent=("rate limit",), GITHUB_TOKEN=TOKEN)


def rate_limit_without_token_names_github_token():
    for code in ("403", "429"):
        _refused(f"/status/{code}", (f"HTTP {code}", "rate limit of the GitHub API without a token", "GITHUB_TOKEN"),
                 runner=lambda **values: call(load(), **values))


def rate_limit_of_a_sent_token_is_named():
    _refused("/status/429", ("HTTP 429", "rate limit of the token"), runner=lambda **values: call(load(), **values),
             GITHUB_TOKEN=TOKEN)


def answer_that_is_no_json_is_named():
    _refused("/garbage", ("not JSON",))


def answer_that_breaks_off_is_named():
    _refused("/truncated", ("broke off", "IncompleteRead"))


def server_that_does_not_answer_is_named():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    url = f"http://127.0.0.1:{port}/releases"
    status, out, err = run(AUTHENTIK_RELEASES=url)
    expect(status != 0 and url in err and "no server answers" in err, f"exit {status}: {err!r}")


def missing_local_file_is_named():
    url = f"file://{Path(__file__).resolve().parent}/no-such-release-list.json"
    status, out, err = run(AUTHENTIK_RELEASES=url)
    expect(status != 0 and err == f"the file {url} of AUTHENTIK_RELEASES does not exist", f"exit {status}: {err!r}")


def unreadable_local_file_is_named():
    url = f"file://{Path(__file__).resolve().parent}/"
    status, out, err = run(AUTHENTIK_RELEASES=url)
    expect(status != 0 and err.startswith(f"the file {url} of AUTHENTIK_RELEASES cannot be read: "), f"exit {status}: {err!r}")


def address_without_scheme_is_named():
    status, out, err = run(AUTHENTIK_RELEASES="api.github.com/repos/goauthentik/authentik/releases")
    expect(status != 0 and err.startswith("AUTHENTIK_RELEASES holds api.github.com/repos/goauthentik/authentik/releases, "
                                          "which is not an address"), f"exit {status}: {err!r}")


CASES = [token_never_reaches_another_host, token_never_travels_over_http_to_github,
         token_reaches_github_and_never_the_target_of_a_redirect, no_token_sends_no_authorization,
         newest_final_release_wins_over_drafts_pre_releases_and_other_tags, only_pre_releases_name_no_version,
         http_status_is_named, rate_limit_without_token_names_github_token, rate_limit_of_a_sent_token_is_named,
         answer_that_is_no_json_is_named, answer_that_breaks_off_is_named, server_that_does_not_answer_is_named,
         missing_local_file_is_named, unreadable_local_file_is_named, address_without_scheme_is_named]


def main():
    names = {case.__name__: case for case in CASES}
    if sys.argv[1:] == ["--list"]:
        print("\n".join(names))
        return
    if len(sys.argv) != 2 or sys.argv[1] not in names:
        sys.exit(f"usage: {sys.argv[0]} --list | <case>, a case of: {' '.join(names)}")
    try:
        names[sys.argv[1]]()
    except AssertionError as error:
        sys.exit(str(error))


if __name__ == "__main__":
    main()
