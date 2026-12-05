#!/usr/bin/env python3
"""INV-DOC-QUOTES: a code block a document says it quotes is in that file, verbatim.

  <!-- quoted from scripts/harness.conf -->
  ```sh
  PROTECTED_PATHS="src"
  ```

The marker is a line of its own, outside fenced code, in the Orientation files or
docs/; the next non-blank line opens the fenced block it vouches for. The block's
content must occur in the named file as one contiguous run of lines, byte for
byte (less the fence's own indent, for a block inside a list item). No line
numbers: an edit elsewhere in the file leaves the quote valid, an edit to the
quoted lines breaks it — the drift a runbook or a guide otherwise shows its
reader without a sign. Quote what the adopter does not edit: a quote of a
line the reader is told to change breaks on the first step.

Findings: the quote not found in its file (subject = doc -> path); the file
missing; a marker with no fenced block after it. A tree with no marker is exit 2.
Usage: doc-quotes.py <tree-root>
"""
import os
import re
import sys

root = os.path.abspath(sys.argv[1])
ORIENTATION = ("CLAUDE.md", "README.md", "LEXICON.md", "CONTRACT.md")
MARKER = re.compile(r"^\s*<!--\s*quoted from\s+(\S+)\s*-->\s*$")
FENCE = re.compile(r"^\s*(```+|~~~+)")

docs = [f for f in ORIENTATION if os.path.isfile(os.path.join(root, f))]
for d, _dirs, files in os.walk(os.path.join(root, "docs")):
    docs += sorted(os.path.relpath(os.path.join(d, f), root) for f in files if f.endswith(".md"))

found, markers = [], 0
for doc in docs:
    with open(os.path.join(root, doc), encoding="utf-8") as fh:
        lines = fh.read().split("\n")
    i, fence = 0, None
    while i < len(lines):
        line = lines[i]
        f = FENCE.match(line)
        if f:
            fence = None if fence and line.strip().startswith(fence) else (fence or f.group(1))
            i += 1
            continue
        m = None if fence else MARKER.match(line)
        if not m:
            i += 1
            continue
        markers += 1
        path, n = m.group(1), i + 1
        j = i + 1
        while j < len(lines) and not lines[j].strip():
            j += 1
        opener = FENCE.match(lines[j]) if j < len(lines) else None
        if not opener:
            found.append((f"{doc} -> {path}", f"line {n}: the marker is not followed by a fenced block"))
            i += 1
            continue
        k = j + 1
        while k < len(lines) and not lines[k].strip().startswith(opener.group(1)):
            k += 1
        indent = lines[j][:len(lines[j]) - len(lines[j].lstrip())]  # a block inside a list item
        block = "\n".join(l[len(indent):] if l.startswith(indent) else l for l in lines[j + 1:k])
        i = k + 1
        target = os.path.join(root, path)
        if not os.path.isfile(target):
            found.append((f"{doc} -> {path}", f"line {n}: no such file to quote from"))
            continue
        with open(target, encoding="utf-8") as fh:
            source = fh.read().split("\n")
        want = block.split("\n")
        if not any(source[s:s + len(want)] == want for s in range(len(source) - len(want) + 1)):
            found.append((f"{doc} -> {path}", f"line {n}: the quoted block is not in {path} verbatim — "
                                              "re-copy it from the file"))

if not markers:
    print(f"doc-quotes: no '<!-- quoted from … -->' marker under {root} — nothing to examine", file=sys.stderr)
    sys.exit(2)
for subject, detail in found:
    print(f"{subject}\t{detail}")
sys.exit(1 if found else 0)
