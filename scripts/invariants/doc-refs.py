#!/usr/bin/env python3
"""INV-DOC-REFS: every reference a document makes to this repository resolves.

Two shapes are read, each where it is meant literally:

  markdown links  every tracked *.md: a relative `[text](target)` names an existing
                  file or directory (resolved from the linking file), and a
                  `#fragment` on a markdown target names one of its headings
  repo paths      the Orientation files (CLAUDE.md, README.md, LEXICON.md,
                  CONTRACT.md) and docs/: a backticked `dir/file` whose first
                  segment is a top-level entry of the tree names an existing path

The 3+1 docs point at the code and at each other by path, and /graduate moves
files; a moved file breaks every reference to it, silently, in the file an agent
reads first. Not read: fenced code, URLs, gitignored paths (runtime files a fresh
clone does not have), and skills (their paths are examples from other projects).

Exit 2 (could not run) for a tree with no markdown (nothing was examined) and for
a tree outside a git work tree (which paths are gitignored cannot be told, and
guessing either way is wrong: a false finding or a silent pass).
Usage: doc-refs.py <tree-root>
"""
import os
import re
import subprocess
import sys

root = os.path.abspath(sys.argv[1])
ORIENTATION = {"CLAUDE.md", "README.md", "LEXICON.md", "CONTRACT.md"}
LINK = re.compile(r"(?<!!)\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
TICK = re.compile(r"`([^`\s]+)`")
REPO_PATH = re.compile(r"^[\w.\-]+(/[\w.\-]+)*/?$")
# The retro set's own trees: each is a whole repository judged on its own, and some
# are broken on purpose. They are not this tree's documents.
FIXTURES = "tests/invariants/fixtures/"


def git(*args, stdin=None):
    return subprocess.run(["git", "-C", root, *args], input=stdin, capture_output=True, text=True)


def markdown_files():
    """Tracked *.md plus untracked, not-ignored ones."""
    out = git("ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "*.md").stdout
    return sorted({f for f in out.split("\0")
                   if f and not f.startswith(FIXTURES) and os.path.isfile(os.path.join(root, f))})


def ignored(paths):
    """The subset of repo-relative paths git ignores. A path is offered as written
    and without its trailing slash: a directory pattern (`dir/`) matches only the
    first form when the directory does not exist."""
    forms = sorted({f for p in paths for f in (p, p.rstrip("/"))})
    if not forms:
        return set()
    proc = git("check-ignore", "--no-index", "--stdin", stdin="\n".join(forms))
    if proc.returncode not in (0, 1):
        print(f"doc-refs: git check-ignore failed: {proc.stderr.strip()}", file=sys.stderr)
        sys.exit(2)
    hit = set(proc.stdout.split("\n"))
    return {p for p in paths if p in hit or p.rstrip("/") in hit}


def prose_lines(path):
    """(line number, text) outside fenced code blocks."""
    fence = None
    with open(os.path.join(root, path), encoding="utf-8") as fh:
        for n, line in enumerate(fh, 1):
            m = re.match(r"^\s*(```+|~~~+)", line)
            if m:
                if fence is None:
                    fence = m.group(1)[:3]
                elif m.group(1).startswith(fence):
                    fence = None
                continue
            if fence is None:
                yield n, line


def anchors(path):
    """GitHub-style heading slugs of a markdown file, duplicates numbered."""
    seen, out = {}, set()
    for _n, line in prose_lines(path):
        m = re.match(r"^#{1,6}\s+(.*?)\s*#*\s*$", line)
        if not m:
            continue
        text = re.sub(r"`|\*\*?|__?|\[([^\]]*)\]\([^)]*\)", r"\1", m.group(1))
        slug = re.sub(r"[^\w\- ]", "", text.strip().lower()).replace(" ", "-")
        k = seen.get(slug, 0)
        seen[slug] = k + 1
        out.add(slug if k == 0 else f"{slug}-{k}")
    return out


if git("rev-parse", "--is-inside-work-tree").stdout.strip() != "true":
    print(f"doc-refs: {root} is not in a git work tree — cannot tell gitignored paths", file=sys.stderr)
    sys.exit(2)
docs = markdown_files()
if not docs:
    print(f"doc-refs: no markdown under {root} — nothing to examine", file=sys.stderr)
    sys.exit(2)

top = set(os.listdir(root)) - {".git"}
found = []  # (subject, detail)
candidates = []  # (doc, line, path) repo paths, filtered for gitignore below
anchor_cache = {}

for doc in docs:
    is_orientation = doc in ORIENTATION or doc.startswith("docs/")
    for n, line in prose_lines(doc):
        for m in LINK.finditer(line):
            target = m.group(1).strip("<>")
            if re.match(r"^[a-z][a-z0-9+.\-]*:", target, re.I):
                continue  # http:, mailto:, ...
            file_part, _, frag = target.partition("#")
            dest = os.path.normpath(os.path.join(os.path.dirname(doc), file_part)) if file_part else doc
            if not os.path.exists(os.path.join(root, dest)):
                found.append((f"{doc} -> {target}", f"line {n}: no such file {dest}"))
                continue
            if frag and dest.endswith(".md"):
                if dest not in anchor_cache:
                    anchor_cache[dest] = anchors(dest)
                if frag.lower() not in anchor_cache[dest]:
                    found.append((f"{doc} -> {target}", f"line {n}: no heading #{frag} in {dest}"))
        if not is_orientation:
            continue
        for m in TICK.finditer(line):
            path = m.group(1).rstrip(".,;:")
            if "/" not in path or not REPO_PATH.match(path) or path.split("/")[0] not in top:
                continue
            candidates.append((doc, n, path))

skip = ignored({p for _d, _n, p in candidates})
for doc, n, path in candidates:
    if path in skip:
        continue
    if not os.path.exists(os.path.join(root, path)):
        found.append((f"{doc} -> {path}", f"line {n}: no such path"))

for subject, detail in found:
    print(f"{subject}\t{detail}")
sys.exit(1 if found else 0)
