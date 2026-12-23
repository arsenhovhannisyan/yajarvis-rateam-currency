"""Print short context around literal needles in (untrusted) files. Run with python3 -I.

usage: ctxgrep.py NEEDLE[,NEEDLE...] FILE... [--width N] [--max N]
"""
import sys

args = sys.argv[1:]
width, maxhits = 200, 8
if "--width" in args:
    i = args.index("--width"); width = int(args[i + 1]); del args[i:i + 2]
if "--max" in args:
    i = args.index("--max"); maxhits = int(args[i + 1]); del args[i:i + 2]
needles = args[0].split(",")
for path in args[1:]:
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        data = f.read()
    for n in needles:
        pos, hits = 0, 0
        while hits < maxhits:
            j = data.find(n, pos)
            if j < 0:
                break
            snippet = data[max(0, j - width): j + len(n) + width].replace("\n", " ")
            print(f"--- {path}:{j} [{n}]\n{snippet}")
            pos, hits = j + 1, hits + 1
