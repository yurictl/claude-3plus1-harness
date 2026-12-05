#!/usr/bin/env python3
"""INV-BUDGETS: every growth budget in scripts/invariants/budgets.json holds.

What grows one reasonable step at a time — the words every session reads, the
rules the grader runs, the skills' text, the open WIP — is never wrong in any one
diff, so no grader catches it and a size rule written in prose regrows under its
own sentence. A budget is a count with a cap, read by code over the whole tree.

budgets.json:
  {"budgets": {"<name>": {"count": "words|lines|files|matches",
                          "paths": ["<glob>", ...],      # relative to the root, ** recurses
                          "pattern": "<regex>",          # matches only: lines that match
                          "base": N, "cap": N,
                          "raised": "<YYYY-MM-DD> <reason>, <who>"}}}

  words    whitespace-separated tokens      lines    non-blank lines
  files    files matched                    matches  lines matching `pattern`

The ratchet: `base` is the count the budget was set at; `cap` is the most the
gate allows. A cap above its base must carry a `raised` note — a raise is a
reviewed line in a diff, never a silent bump — and budgets.json is calibration
material, so it cannot be raised in the push that needs the room. Lowering a cap
to lock in a removal needs no note.

Findings (subject = the budget's name): over its cap; a raise without a note; paths
that match no file (a budget that counts nothing passes forever). A missing or
malformed budgets.json is exit 2.

Usage: budgets.py <tree-root> [--table]   (--table prints count / cap, exits 0)
"""
import glob
import json
import os
import re
import sys

root = os.path.abspath(sys.argv[1])
table = "--table" in sys.argv[2:]
CONFIG = os.path.join(root, "scripts", "invariants", "budgets.json")
RAISED = re.compile(r"^\d{4}-\d{2}-\d{2} \S.*, \S.*$")
KINDS = ("words", "lines", "files", "matches")


def fail(msg):
    print(f"budgets: {msg}", file=sys.stderr)
    sys.exit(2)


def files_for(patterns):
    out = set()
    for pat in patterns:
        for f in glob.glob(os.path.join(root, pat), recursive=True):
            if os.path.isfile(f):
                out.add(f)
    return sorted(out)


def count(spec, files):
    kind = spec["count"]
    if kind == "files":
        return len(files)
    total = 0
    rx = re.compile(spec["pattern"], re.M) if kind == "matches" else None
    for f in files:
        with open(f, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
        if kind == "words":
            total += len(text.split())
        elif kind == "lines":
            total += sum(1 for l in text.splitlines() if l.strip())
        else:
            total += len(rx.findall(text))
    return total


if not os.path.exists(CONFIG):
    fail(f"{os.path.relpath(CONFIG, root)} not found — nothing to examine")
try:
    with open(CONFIG, encoding="utf-8") as fh:
        budgets = json.load(fh)["budgets"]
except (ValueError, KeyError) as e:
    fail(f"{os.path.relpath(CONFIG, root)} is malformed: {e}")
if not budgets:
    fail("no budgets defined — nothing to examine")

findings, rows = [], []
for name, spec in budgets.items():
    if spec.get("count") not in KINDS:
        fail(f"{name}: count must be one of {', '.join(KINDS)}")
    if not isinstance(spec.get("paths"), list) or not spec["paths"]:
        fail(f"{name}: paths must be a non-empty list of globs")
    if not all(isinstance(spec.get(k), int) for k in ("base", "cap")):
        fail(f"{name}: base and cap must be integers")
    if spec["count"] == "matches":
        try:
            re.compile(spec.get("pattern") or "")
        except re.error as e:
            fail(f"{name}: bad pattern: {e}")
        if not spec.get("pattern"):
            fail(f"{name}: a matches budget needs a pattern")

    files = files_for(spec["paths"])
    if not files:
        findings.append((name, f"paths {spec['paths']} match no file — fix them or remove the budget"))
        rows.append((name, "-", spec["cap"]))
        continue
    n = count(spec, files)
    rows.append((name, n, spec["cap"]))
    if n > spec["cap"]:
        findings.append((name, f"{n}, over its cap of {spec['cap']}: cut, or raise the cap with a note in its own push"))
    if spec["cap"] > spec["base"] and not RAISED.match(spec.get("raised", "")):
        findings.append((name, f'cap {spec["cap"]} over its base {spec["base"]} without a '
                               f'"raised": "<YYYY-MM-DD> <reason>, <who>" note'))

if table:
    w = max(len(r[0]) for r in rows)
    for name, n, cap in rows:
        print(f"{name:<{w}}  {n:>7} / {cap}")
    sys.exit(0)
for subject, detail in findings:
    print(f"{subject}\t{detail}")
sys.exit(1 if findings else 0)
