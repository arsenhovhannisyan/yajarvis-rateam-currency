"""Pack plugin/rate-am into dist/rate-am.zip (plugin.json + main.lua only, flat, no secrets).

python3 -I tools/build_zip.py
"""
import json
import os
import re
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "plugin", "rate-am")
OUT = os.path.join(ROOT, "dist", "rate-am.zip")

with open(os.path.join(SRC, "plugin.json"), encoding="utf-8") as f:
    m = json.load(f)
assert m["kind"] == "lua" and m["api"] == 1 and re.fullmatch(r"[a-z0-9][a-z0-9-]{1,31}", m["id"]), "manifest"
assert m["main"] == "main.lua" and os.path.getsize(os.path.join(SRC, "main.lua")) <= 512 * 1024, "main"
for s in m["settings"]:
    if s["type"] == "password":
        assert s.get("default", "") == "", "password setting must not ship a default"
os.makedirs(os.path.dirname(OUT), exist_ok=True)
with zipfile.ZipFile(OUT, "w", zipfile.ZIP_DEFLATED) as z:
    for name in ("plugin.json", "main.lua"):
        z.write(os.path.join(SRC, name), name)
with zipfile.ZipFile(OUT) as z:
    print(OUT, os.path.getsize(OUT), "bytes:", [(i.filename, i.file_size) for i in z.infolist()])
sys.exit(0)
