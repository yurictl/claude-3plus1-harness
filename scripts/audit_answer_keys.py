#!/usr/bin/env python3
"""Who was wrong on a MISS — the grader or the answer key? (Rule 4, 28-11-2026)

The replay scores a MISS as the grader's failure. In the source deployment it
twice was the key's (a key demanding a [WARNING] when an existing [BLOCKER] rule
covered the case; a substring key that passed prose). Public evals fail correct
work the same way (Eugene Yan's audit: 8 of 12). This script makes the second
reading explicit instead of leaving it to whoever happens to look.

For each MISS or FLAKY fixture in the latest replay (a failing sample is stored), a blind judge in its own
context (`claude -p`, pinned GRADER_MODEL, no rubric, no access to the repo)
gets the case, the key and the grader's output, and answers one of:

  GRADER_WRONG  the defect is real and the output does not name it
  KEY_WRONG     the output names the defect; the key is too narrow/wrong
  CASE_WRONG    the case does not actually exhibit the defect the key asks for
  AMBIGUOUS     cannot tell

Verdicts go to .claude/telemetry/key-audit.jsonl. A verdict is a lead for a
human, never an edit: a KEY_WRONG on a held-out fixture still may not be
"fixed" by loosening its key after reading the rule (conventions.md § Calibration).

Usage: audit_answer_keys.py [--dry-run]
"""
import datetime
import json
import os
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TDIR = pathlib.Path(os.environ.get("TELEMETRY_DIR", ROOT / ".claude/telemetry"))
GOLDEN = ROOT / "tests/golden"
VERDICTS = ("GRADER_WRONG", "KEY_WRONG", "CASE_WRONG", "AMBIGUOUS")

PROMPT = """You audit one test case of an automated reviewer. You are not the reviewer.
Inputs: (1) the CASE the reviewer was given, (2) the KEY — a regex the reviewer's
output was required to match on one finding line, (3) the reviewer's OUTPUT, which
did NOT match the key.

Decide which part is wrong, and answer on the first line with exactly one of:
GRADER_WRONG — the case has the defect the key targets and the output fails to name it
KEY_WRONG — the output does name that defect (other wording, severity or line shape) and the key is too narrow or wrong
CASE_WRONG — the case does not actually contain the defect the key asks for
AMBIGUOUS — cannot tell from the inputs
Then one line of reason. Nothing else.

=== CASE ===
{case}

=== KEY ===
{key}

=== OUTPUT ===
{output}
"""


def conf(name):
    text = (ROOT / "scripts/harness.conf").read_text()
    m = re.search(rf'^{name}="?([^"\n]+)"?', text, re.M)
    if not m:
        sys.exit(f"{name} is not set in scripts/harness.conf")
    return m.group(1)


def latest_misses():
    rows = []
    path = TDIR / "replay.jsonl"
    if path.exists():
        for line in path.read_text().splitlines():
            try:
                r = json.loads(line)
            except ValueError:
                continue
            if not r.get("ablation"):
                rows.append(r)
    if not rows:
        return None, []
    last = rows[-1]
    return last, [f for f in last.get("fixtures", []) if f.get("verdict") in ("miss", "flaky")]


def judge(model, case, key, output):
    env = dict(os.environ)
    p = subprocess.run(["claude", "-p", "--output-format", "json", "--model", model,
                        PROMPT.format(case=case, key=key, output=output)],
                       capture_output=True, text=True, env=env)
    try:
        d = json.loads(p.stdout)
    except ValueError:
        return None, f"exit {p.returncode}, not JSON"
    text = (d.get("result") or "").strip()
    if p.returncode or d.get("is_error") or d.get("subtype") != "success" or not text:
        return None, f"grader error: {text[:120]!r}"
    head, _, rest = text.partition("\n")
    verdict = head.strip().split()[0].strip("*:—-") if head.strip() else ""
    if verdict not in VERDICTS:
        return None, f"unparseable verdict: {head[:80]!r}"
    # The reason may follow on the same line ("KEY_WRONG — ...") or on the next.
    same_line = head.strip()[len(head.strip().split()[0]):].strip(" *:—-")
    return verdict, (rest.strip() or same_line)[:400]


def main(argv):
    dry = "--dry-run" in argv
    model = conf("GRADER_MODEL")
    errors = 0
    run, misses = latest_misses()
    if run is None:
        print("no replay yet — make replay")
        return 0
    print(f"latest replay {run['ts']} — {len(misses)} miss/flaky fixture(s)")
    for f in misses:
        label = f"{f['set']}/{f['fixture']}"
        d = GOLDEN / f["set"] / f["fixture"]
        cases = sorted(d.glob("case.*"))
        if "output" not in f or not cases:
            print(f"  SKIP {label} — no stored failing sample or no case file; re-run make replay")
            continue
        key = (d / "expected.txt").read_text().strip().splitlines()[0]
        if dry:
            print(f"  WOULD AUDIT {label}  key=/{key}/")
            continue
        verdict, reason = judge(model, cases[0].read_text(), key, f["output"])
        if verdict is None:
            errors += 1
            print(f"  ERROR {label} — {reason}")
            continue
        print(f"  {verdict:<12} {label} — {reason}")
        TDIR.mkdir(parents=True, exist_ok=True)
        with (TDIR / "key-audit.jsonl").open("a") as fh:
            fh.write(json.dumps({
                "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                "set": f["set"], "fixture": f["fixture"], "replay_verdict": f["verdict"],
                "replay_ts": run["ts"], "rubric_sha256": run.get("rubric_sha256"),
                "model": model, "key": key, "verdict": verdict, "reason": reason,
            }, ensure_ascii=False) + "\n")
    return 2 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
