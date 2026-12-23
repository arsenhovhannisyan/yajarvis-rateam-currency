"""Exploration helper: dump RSC rows that look like org / rates objects. python3 -I."""
import json
import re
import sys

path = sys.argv[1]
raw = open(path, encoding="utf-8").read()
if raw.lstrip().startswith("<"):
    parts = re.findall(r'self\.__next_f\.push\(\[1,("(?:[^"\\]|\\.)*")\]\)', raw)
    raw = "".join(json.loads(p) for p in parts)
rows = {}
for line in raw.split("\n"):
    m = re.match(r"^([0-9a-f]+):(.*)$", line)
    if m:
        rows[m.group(1)] = m.group(2)
print("rows", len(rows))
kinds = {}
for k, v in rows.items():
    kinds[v[:1]] = kinds.get(v[:1], 0) + 1
print("kinds", kinds)
needle = sys.argv[2] if len(sys.argv) > 2 else "organizationType"
n = 0
for k, v in rows.items():
    if needle in v:
        i = v.find(needle)
        print(k, len(v), v[max(0, i - 400): i + 400])
        n += 1
        if n > 3:
            break
