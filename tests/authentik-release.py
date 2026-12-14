#!/usr/bin/env python3
"""Prints the version of the newest Authentik release, such as 2026.8.7.

ghcr.io/goauthentik/server has no `latest` tag, so the OIDC e2e stack builds its Authentik image from the newest
release on GitHub: the highest version among the published releases that are not pre-releases and carry a tag
version/X.Y.Z, regardless of which release GitHub marks as the latest. AUTHENTIK_RELEASES replaces the GitHub
address; the ownership tests point it at a local file or server. A token in GITHUB_TOKEN or GH_TOKEN raises the rate
limit of the GitHub API; it goes over https to api.github.com only, and never to the target of a redirect.

Usage: python3 tests/authentik-release.py
"""
import http.client
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

# the only host that receives the token, and the only scheme it travels over
GITHUB = "api.github.com"
TOKEN_SCHEME = "https"
TAG = re.compile(r"version/([0-9]+\.[0-9]+\.[0-9]+)")


def newest(releases):
    """The highest version/X.Y.Z of the published releases that are not pre-releases, or None."""
    versions = []
    for release in releases if isinstance(releases, list) else []:
        if not isinstance(release, dict) or release.get("draft") is not False or release.get("prerelease") is not False:
            continue
        tag = release.get("tag_name")
        match = TAG.fullmatch(tag) if isinstance(tag, str) else None
        if match:
            versions.append(match.group(1))
    return max(versions, key=lambda version: tuple(int(part) for part in version.split(".")), default=None)


def main():
    url = os.environ.get("AUTHENTIK_RELEASES") or f"https://{GITHUB}/repos/goauthentik/authentik/releases?per_page=100"
    try:
        address = urllib.parse.urlsplit(url)
        request = urllib.request.Request(url, headers={"Accept": "application/vnd.github+json",
                                                       "User-Agent": "authentik-release-check"})
    except ValueError as error:
        sys.exit(f"AUTHENTIK_RELEASES holds {url}, which is not an address: {error}")
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    github = address.scheme == TOKEN_SCHEME and address.hostname == GITHUB
    if token and github:
        request.add_unredirected_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            releases = json.load(response)
    except urllib.error.HTTPError as error:
        # closed, since Python 3.15 reports an HTTPError left open as a ResourceWarning
        with error:
            if github and error.code in (403, 429):
                if token:
                    limit = "the rate limit of the token in GITHUB_TOKEN or GH_TOKEN is reached"
                else:
                    limit = "the rate limit of the GitHub API without a token is reached; a GitHub token in GITHUB_TOKEN raises it"
                sys.exit(f"GitHub refuses the release list at {url} with HTTP {error.code}: {limit}")
            sys.exit(f"the release list at {url} answers HTTP {error.code} {error.reason}")
    except urllib.error.URLError as error:
        if address.scheme == "file":
            if isinstance(error.reason, FileNotFoundError):
                sys.exit(f"the file {url} of AUTHENTIK_RELEASES does not exist")
            sys.exit(f"the file {url} of AUTHENTIK_RELEASES cannot be read: {error.reason}")
        sys.exit(f"no server answers at {url}: {error.reason}")
    except (OSError, http.client.HTTPException) as error:
        sys.exit(f"the answer at {url} broke off: {error!r}")
    except ValueError as error:
        sys.exit(f"the answer at {url} is not JSON: {error}")
    version = newest(releases)
    if version is None:
        sys.exit(f"no release at {url} is published, not a pre-release and tagged version/X.Y.Z")
    print(version)


if __name__ == "__main__":
    main()
