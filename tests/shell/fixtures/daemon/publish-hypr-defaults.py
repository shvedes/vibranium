#!/usr/bin/env python3
"""Publish hypr.pub.json the way a freshly started daemon does.

Usage: publish-hypr-defaults.py <catalog.jsonc> <pub-dir>

HyprlandSettings takes its schema and defaults from the daemon publication
and never reads the catalog itself. Probes run without a daemon, so without
this file every hypr.* value is undefined and MotionPolicy, which only
accepts an explicit true, switches all animations off. The schema is the
hypr subset of the real catalog (HyprDomain::ensureSchema), so probes see the
shipped defaults.
"""
import hashlib
import json
import os
import re
import sys

EPOCH = "probe-fixture-epoch"
REVISION = 1


def strip_jsonc(text):
    # Strings first, so a // inside a value is never taken for a comment.
    token = re.compile(r'"(?:\\.|[^"\\])*"|//[^\n]*|/\*.*?\*/', re.S)
    text = token.sub(lambda m: m[0] if m[0].startswith('"') else " ", text)
    comma = re.compile(r'"(?:\\.|[^"\\])*"|,(?=\s*[}\]])', re.S)
    return comma.sub(lambda m: m[0] if m[0].startswith('"') else "", text)


def hypr_schema(catalog_path):
    with open(catalog_path, encoding="utf-8") as fh:
        root = json.loads(strip_jsonc(fh.read()))
    pages = []
    for page in root["pages"]:
        if page.get("group") != "hypr":
            continue
        page = dict(page)
        if isinstance(page.get("options"), list):
            page["options"] = [o for o in page["options"]
                               if str(o.get("key", "")).startswith("hypr.")]
        pages.append(page)
    return {"width": root.get("width", 0), "title": root.get("title", ""), "pages": pages}


def main():
    catalog, pub = sys.argv[1:3]
    os.makedirs(pub, exist_ok=True)
    body = json.dumps({
        "revision": REVISION, "epoch": EPOCH, "schema": hypr_schema(catalog),
        "desired": {}, "observed": {}, "observedRevision": 0,
        "pendingObservation": [], "presets": [], "instance": "", "fault": "",
    }).encode()
    with open(os.path.join(pub, "hypr.pub.json"), "wb") as fh:
        fh.write(body)
    # The manifest goes last: it is what makes the set readable.
    with open(os.path.join(pub, "manifest.json"), "w", encoding="utf-8") as fh:
        json.dump({"revision": REVISION, "epoch": EPOCH,
                   "files": {"hypr.pub.json": hashlib.sha256(body).hexdigest()}}, fh)


if __name__ == "__main__":
    main()
