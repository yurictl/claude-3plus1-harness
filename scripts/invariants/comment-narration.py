#!/usr/bin/env python3
"""INV-COMMENT-NARRATION: comments in the product describe the code, not the work
that produced it.

A comment written from inside a session — "this PR switches to…", "added in this
task", "since ADR-7 the cache…" — dates the code against an event. When the
session closes there is no "this PR" left, only the code, and the reader has to
reconstruct a history to decode a sentence about the present. The history has a
home in the 3+1 docs (decisions, WIP); the comment cites it, it does not narrate
it. A bare citation ("see ADR-7") is fine; an elapsed-time preposition in front
of one is narration.

Read: the comment part of each line of every tracked text file under the
PROTECTED_PATHS in scripts/harness.conf (`#`, `//`, `--`, `;`, `/*`, `*`). Only
two high-precision shapes are matched; judgement-shaped narration ("no longer",
"previously", "used to") is the rubric's to grade, not this check's.

A tree with no file under the protected paths is exit 2: nothing was examined.
Usage: comment-narration.py <tree-root>
"""
import os
import re
import subprocess
import sys

root = os.path.abspath(sys.argv[1])
SESSION = re.compile(r"\bthis\s+(plan|pr|pull request|session|task|ticket|sprint|iteration)\b", re.I)
ELAPSED = re.compile(r"\b(before|since|until|after|as of)\s+(plan|adr|phase|pr|ticket|task|issue)[\s#-]*\d+", re.I)
COMMENT = re.compile(r"(?:^\s*(?:#|//|--|;|/\*|\*)|\s(?:#|//|--)\s)(.*)$")

conf = os.path.join(root, "scripts", "harness.conf")
m = re.search(r'^PROTECTED_PATHS="?([^"\n]*)"?', open(conf, encoding="utf-8").read(), re.M) if os.path.exists(conf) else None
if not m or not m.group(1).split():
    print("comment-narration: no PROTECTED_PATHS in scripts/harness.conf — nothing to examine", file=sys.stderr)
    sys.exit(2)
proc = subprocess.run(["git", "-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--",
                       *m.group(1).split()], capture_output=True, text=True)
if proc.returncode != 0:
    print(f"comment-narration: {root} is not in a git work tree", file=sys.stderr)
    sys.exit(2)
files = sorted(f for f in proc.stdout.split("\0") if f and os.path.isfile(os.path.join(root, f)))
if not files:
    print(f"comment-narration: no file under {m.group(1)} — nothing to examine", file=sys.stderr)
    sys.exit(2)

found = 0
for f in files:
    try:
        with open(os.path.join(root, f), encoding="utf-8") as fh:
            lines = fh.read().split("\n")
    except UnicodeDecodeError:
        continue  # binary
    for n, line in enumerate(lines, 1):
        c = COMMENT.search(line)
        if not c:
            continue
        for rx in (SESSION, ELAPSED):
            hit = rx.search(c.group(1))
            if hit:
                print(f"{f} -> {hit.group(0)}\tline {n}: narration in a comment — state what the code does, "
                      "cite the decision without dating the code against it")
                found += 1
                break
sys.exit(1 if found else 0)
