#!/usr/bin/env python3
"""Check the public site over HTTPS. No secret needed.

- Every page of site/ (and /) answers 200, with the security headers of infra/main.tf.
- A folder without its final slash (/fr) is redirected to it (/fr/); a missing page answers 404.
- With --content, each page's body must also be the one in site/ (right after a deployment;
  the weekly check leaves it out, as main may hold changes not published yet).

Retries for a while, since a deployment or purge takes some time to reach every CDN edge.
The address is the first argument, else https://<hostname of site.json>, or the pull zone's own
https://<pullzone>.b-cdn.net while site.json "attach_hostname" is false.
"""

from __future__ import annotations

import argparse
import sys
import time
import urllib.error
import urllib.request

import bunny

ATTEMPTS = 6
DELAY = 20  # seconds between attempts
HEADERS = ("content-security-policy", "strict-transport-security", "x-content-type-options",
           "referrer-policy")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def fetch(url: str) -> tuple[int, dict, bytes]:
    req = urllib.request.Request(url, headers={"User-Agent": "smoke-test", "Cache-Control": "no-cache"})
    try:
        with OPENER.open(req, timeout=30) as r:
            return r.status, {k.lower(): v for k, v in r.headers.items()}, r.read()
    except urllib.error.HTTPError as e:
        return e.code, {k.lower(): v for k, v in e.headers.items()}, b""
    except OSError as e:
        return 0, {}, str(e).encode()


def check(base: str, content: bool) -> list[str]:
    errors = []
    pages = sorted(bunny.SITE_DIR.rglob("index.html"))
    for local in pages:
        folder = local.parent.relative_to(bunny.SITE_DIR).as_posix()
        path = "/" if folder == "." else f"/{folder}/"
        status, headers, body = fetch(base + path)
        if status != 200:
            errors.append(f"{path}: HTTP {status}")
            continue
        missing = [h for h in HEADERS if h not in headers]
        if missing:
            errors.append(f"{path}: no {', '.join(missing)} header")
        if content and body != local.read_bytes():
            errors.append(f"{path}: content differs from site/{local.relative_to(bunny.SITE_DIR)}")
    status, headers, _ = fetch(base + "/fr")
    if status != 301 or not headers.get("location", "").endswith("/fr/"):
        errors.append(f"/fr: HTTP {status} to {headers.get('location')!r}, expected 301 to /fr/")
    status, _, _ = fetch(base + "/no-such-page/")
    if status != 404:
        errors.append(f"/no-such-page/: HTTP {status}, expected 404")
    return errors


def default_base() -> str:
    """The public hostname, or the pull zone's own until the hostname is attached (site.json)."""
    cfg = bunny.site_config()
    if cfg.get("attach_hostname", True):
        return "https://" + cfg["hostname"]
    return f"https://{cfg['pullzone']}.b-cdn.net"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("base", nargs="?", help="address of the site (default: hostname of site.json)")
    ap.add_argument("--content", action="store_true", help="also compare each page with site/")
    args = ap.parse_args()
    base = (args.base or default_base()).rstrip("/")
    for attempt in range(1, ATTEMPTS + 1):
        errors = check(base, args.content)
        if not errors:
            print(f"{base}: every page served" + (" as in site/." if args.content else "."))
            return 0
        print(f"Attempt {attempt}/{ATTEMPTS}: {len(errors)} problem(s).", flush=True)
        if attempt < ATTEMPTS:
            time.sleep(DELAY)
    print("\n".join(errors))
    return 1


if __name__ == "__main__":
    sys.exit(main())
