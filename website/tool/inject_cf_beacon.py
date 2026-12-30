#!/usr/bin/env python3
"""Add the Cloudflare Web Analytics beacon to every page of the built site.

Usage: inject_cf_beacon.py <build dir>   (website/build/jaspr)

The site's HTML comes from four places: Jaspr's own routes, the docs layout,
claat's codelab export and the /try example app. A tag added to one template
misses the others, so the beacon goes in here, after everything is built and
assembled, before `</body>` of every `*.html` file. Run it last, right before
the deploy: website/deploy.sh and .github/workflows/firebase-hosting-merge.yml
call it, and .github/workflows/website-build-check.yml runs it on each PR.

The flutteredge.ai apex is "DNS only" in Cloudflare, so its proxy never sees
the traffic; this beacon is what counts visits. The token is public: it is in
every page served.

It is idempotent (a page that already has the beacon is left as it is) and it
fails, rather than skipping, on a page it cannot place the beacon in: a page
without exactly one `</body>` would otherwise go uncounted with a green build.
Files under try/assets/ are not pages: they are what the example app's packages
bundle (flutter_inappwebview ships an HTML file there), so they are skipped.
"""

import pathlib
import sys

BEACON_SRC = "https://static.cloudflareinsights.com/beacon.min.js"
BEACON = (
    f'<script defer src="{BEACON_SRC}" '
    "data-cf-beacon='{\"token\": \"bdcc9485497741bf99e4ae02ba3bf18c\"}'>"
    "</script>"
)


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    root = pathlib.Path(sys.argv[1])
    app_assets = root / "try" / "assets"
    pages = sorted(page for page in root.rglob("*.html")
                   if app_assets not in page.parents)
    if not pages:
        print(f"ERROR: no *.html under {root}", file=sys.stderr)
        return 1

    added = kept = 0
    bad = []
    for page in pages:
        text = page.read_text(encoding="utf-8")
        if text.count("</body>") != 1:
            bad.append(f"{page.relative_to(root)}: "
                       f"{text.count('</body>')} </body> tags")
            continue
        if BEACON_SRC in text:
            kept += 1
            continue
        page.write_text(text.replace("</body>", BEACON + "</body>"),
                        encoding="utf-8")
        added += 1

    if bad:
        print("ERROR: cannot place the beacon in:", file=sys.stderr)
        for line in bad:
            print(f"  {line}", file=sys.stderr)
        return 1
    print(f"Cloudflare beacon: added to {added} page(s), "
          f"already in {kept}, {len(pages)} in total.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
