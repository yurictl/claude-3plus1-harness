#!/usr/bin/env python3
"""INV-DOC-INDEX-ROWS: every row of a marked roster is a pointer, not an abstract.

A roster is a region of an Orientation file or a docs/ file that a session reads
to find the right document without opening the others — the CLAUDE.md map, an
ADR index, a WIP list. Each row is at most `cap` bytes (UTF-8):

  <!-- roster:begin cap=200 -->
  | What | Where |
  ...
  <!-- roster:end -->

Rows grow toward summaries of what they point at, one reasonable sentence at a
time, and a one-line-per-row rule written above the table does not stop it (a
sibling project's index regrew 7.1x in eight days under exactly that sentence).
The cap is in the marker so each roster states its own.

A marker is a line of its own, outside fenced code: a marker quoted in prose or
in an example is not one.

Findings: a row over its cap (subject = file -> the row's first words); a begin
with no end, an end with no begin, a begin inside a region, a begin without a
valid cap. A tree with no roster region at all is exit 2: nothing was examined.
Usage: doc-index-rows.py <tree-root>
"""
import os
import re
import sys

root = os.path.abspath(sys.argv[1])
ORIENTATION = ("CLAUDE.md", "README.md", "LEXICON.md", "CONTRACT.md")
BEGIN = re.compile(r"^\s*<!--\s*roster:begin\b(.*?)-->\s*$")
END = re.compile(r"^\s*<!--\s*roster:end\s*-->\s*$")
FENCE = re.compile(r"^\s*(```|~~~)")
CAP = re.compile(r"\bcap=(\d+)\b")

docs = [f for f in ORIENTATION if os.path.isfile(os.path.join(root, f))]
for d, _dirs, files in os.walk(os.path.join(root, "docs")):
    docs += sorted(os.path.relpath(os.path.join(d, f), root) for f in files if f.endswith(".md"))

found, regions = [], 0
for doc in docs:
    with open(os.path.join(root, doc), encoding="utf-8") as fh:
        lines = fh.read().split("\n")
    cap, opened, fenced = None, None, False
    for n, line in enumerate(lines, 1):
        if FENCE.match(line):
            fenced = not fenced
            continue
        if fenced:
            continue
        b, e = BEGIN.search(line), END.search(line)
        if b:
            if opened:
                found.append((f"{doc}:{n}", f"roster:begin inside the region opened on line {opened}"))
            m = CAP.search(b.group(1))
            if not m or int(m.group(1)) <= 0:
                found.append((f"{doc}:{n}", "roster:begin needs cap=<bytes>"))
            cap, opened = (int(m.group(1)) if m else None), n
            regions += 1
            continue
        if e:
            if not opened:
                found.append((f"{doc}:{n}", "roster:end with no roster:begin"))
            cap, opened = None, None
            continue
        if opened and cap and line.strip():
            size = len(line.encode("utf-8"))
            if size > cap:
                head = " ".join(re.sub(r"[|`*]", " ", line).split()[:4])
                found.append((f"{doc} -> {head}", f"line {n}: {size} bytes, over the roster's cap of {cap} — "
                                                  "point at the document, do not summarize it"))
    if opened:
        found.append((f"{doc}:{opened}", "roster:begin with no roster:end"))

if not regions:
    print(f"doc-index-rows: no roster:begin region under {root} — nothing to examine", file=sys.stderr)
    sys.exit(2)
for subject, detail in found:
    print(f"{subject}\t{detail}")
sys.exit(1 if found else 0)
