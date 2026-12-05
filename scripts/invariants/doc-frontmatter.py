#!/usr/bin/env python3
"""INV-DOC-FRONTMATTER: every document under docs/ opens with a frontmatter block
that sets title, summary, status and updated, each non-empty.

The summary is what a session reads instead of the document; the status says
whether it is live (open WIP, accepted ADR, superseded); /graduate and start-work
copy the shape from an existing file, so one malformed file propagates. Values
are not judged: the date format and the status vocabulary are the project's.

A tree with no docs/*.md is exit 2: nothing was examined.
Usage: doc-frontmatter.py <tree-root>
"""
import os
import re
import sys

REQUIRED = ("title", "summary", "status", "updated")
root = os.path.abspath(sys.argv[1])
docs_dir = os.path.join(root, "docs")

docs = sorted(
    os.path.relpath(os.path.join(d, f), root)
    for d, _dirs, files in os.walk(docs_dir)
    for f in files if f.endswith(".md")
)
if not docs:
    print(f"doc-frontmatter: no markdown under {docs_dir} — nothing to examine", file=sys.stderr)
    sys.exit(2)

found = 0
for doc in docs:
    with open(os.path.join(root, doc), encoding="utf-8") as fh:
        lines = fh.read().split("\n")
    if lines[0].strip() != "---" or "---" not in (l.strip() for l in lines[1:]):
        print(f"{doc}\tno frontmatter block (--- ... ---) on line 1")
        found += 1
        continue
    block = lines[1:[l.strip() for l in lines[1:]].index("---") + 1]
    keys = {}
    for line in block:
        m = re.match(r"^([A-Za-z_][\w-]*):\s*(.*)$", line)
        if m:
            keys[m.group(1)] = m.group(2).strip().strip("\"'")
    missing = [k for k in REQUIRED if not keys.get(k)]
    if missing:
        print(f"{doc}\tfrontmatter lacks {', '.join(missing)}")
        found += 1
sys.exit(1 if found else 0)
