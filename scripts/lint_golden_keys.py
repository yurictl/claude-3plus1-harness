#!/usr/bin/env python3
"""Static audit of the golden-set answer keys (expected.txt) — no LLM, no network.

The replay calibrates the grader against the keys; nothing calibrated the keys.
A loose key is a false-positive machine: a bare word matches any prose that
mentions it, so the replay records a catch the grader never made. Public evals
fail the same way at scale (Eugene Yan's audit: ~55% of AutomationBench
assertions are substring checks; the grader failed correct work in 8 of 12).

Rules, per fixture under GOLDEN_ROOT/<set>/<case>/:
  K1  expected.txt exists and its first non-blank line is non-empty
  K2  clean/ fixtures are exactly NONE; other sets never are
  K3  a positive key compiles as a regex
  K4  a positive key starts with the severity anchor `\\[` (e.g. `\\[BLOCKER\\].*secret`),
      so it can only match a finding line — replay.sh matches per finding line
  K5  the key must not match a contentless finding or the clean sentinel

Exit 0 clean, 1 on any violation.  Usage: lint_golden_keys.py [GOLDEN_ROOT]
"""
import pathlib
import re
import sys

ANCHOR = re.compile(r"^\\\[")
SENTINEL = "NO FINDINGS"


def first_line(p):
    for line in p.read_text().replace("\r", "").splitlines():
        if line.strip():
            return line.strip()
    return ""


def lint(root):
    problems = []
    for case_dir in sorted(p for p in root.glob("*/*/") if p.is_dir()):
        gset, label = case_dir.parent.name, f"{case_dir.parent.name}/{case_dir.name}"
        exp = case_dir / "expected.txt"
        if not exp.exists():
            problems.append(f"K1 {label}: no expected.txt")
            continue
        want = first_line(exp)
        if not want:
            problems.append(f"K1 {label}: empty expected.txt")
            continue
        if gset == "clean":
            if want != "NONE":
                problems.append(f"K2 {label}: clean fixture key must be NONE, got /{want}/")
            continue
        if want == "NONE":
            problems.append(f"K2 {label}: NONE outside clean/ — a positive fixture that expects nothing")
            continue
        try:
            rx = re.compile(want)
        except re.error as e:
            problems.append(f"K3 {label}: not a regex ({e})")
            continue
        if not ANCHOR.match(want):
            problems.append(f"K4 {label}: key /{want}/ is not anchored to a finding line")
        if rx.search(SENTINEL) or rx.fullmatch("[BLOCKER]") or rx.search("[BLOCKER] —"):
            problems.append(f"K5 {label}: key /{want}/ matches a contentless finding or the clean sentinel")
    return problems


def main():
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "tests/golden")
    problems = lint(root)
    for p in problems:
        print(p)
    n = sum(1 for _ in root.glob("*/*/expected.txt"))
    print(f"answer keys: {n} checked, {len(problems)} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
