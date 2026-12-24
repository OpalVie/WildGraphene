#!/usr/bin/env python3
"""Resolve the YukiZygisk all-KMI zip download URL (fuzzy, self-healing).

Reads the spec from $YUKI_SPEC (the provenance 'yukizygisk_zip_url' value):
  - an explicit https URL -> printed back unchanged (fully pinned/reproducible)
  - 'latest' (the default) -> fuzzy-resolve the newest GitHub release that
                              actually publishes an all-KMI arm64 zip asset,
                              so an ephemeral/pruned CI tag never dead-links and
                              a renamed asset or new CI number still matches.

Prints the chosen URL to stdout, or exits non-zero so the build's signing step
fails soft (warn + skip, kernel/OTA build continues). It never fails the build
on its own. Does no signing and trusts nothing: the caller still verifies an
optional sha256, extracts the KMI, and signs with the build's own module key.
"""
import json
import os
import re
import sys
import urllib.request

REPO = os.environ.get("YUKI_REPO", "Rouyashiki/YukiZygisk")
# Fuzzy asset match: tolerate separator/wording drift in the zip name, e.g.
# "YukiZygisk-v0.7.0-10240-all-kmi-arm64-v8a.zip".
ASSET_RE = re.compile(r"all[-_ ]?kmi.*arm64.*\.zip$", re.IGNORECASE)


def _get(url):
    req = urllib.request.Request(
        url,
        headers={"Accept": "application/vnd.github+json",
                 "User-Agent": "wildgraphene-build"},
    )
    token = os.environ.get("GITHUB_TOKEN")
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)


def main():
    spec = (os.environ.get("YUKI_SPEC") or "latest").strip()
    if spec.lower().startswith("http"):
        print(spec)
        return 0
    # Anything else ("latest") -> newest release carrying a matching asset.
    # The API returns releases newest-first and includes prereleases/CI tags.
    releases = _get(f"https://api.github.com/repos/{REPO}/releases?per_page=30")
    for rel in releases:
        for asset in rel.get("assets", []):
            if ASSET_RE.search(asset.get("name", "")):
                print(asset["browser_download_url"])
                return 0
    sys.stderr.write("resolve-yukizygisk: no all-KMI arm64 zip in recent releases\n")
    return 1


if __name__ == "__main__":
    sys.exit(main())
