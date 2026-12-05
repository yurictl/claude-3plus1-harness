#!/usr/bin/env bash
# PreToolUse(Bash) hook: gate `git push` behind a fresh /review grade when
# protected paths changed, and protect the harness itself from tampering.
# Paths come from scripts/harness.conf.
#
# Contract (Claude Code hooks):
#   stdin  — JSON: {"tool_name": "...", "tool_input": {"command": "..."}, ...}
#   exit 0 — allow the tool call
#   exit 2 — block it; stderr is shown to the agent as the reason
#
# Four gates, in order:
#   1. Anchor integrity — hand-editing .claude/grade-ok or .claude/last-grade.json
#      via Bash is blocked; the only writer is scripts/grade-marker.sh. The
#      Write/Edit path is covered by hooks/protect-anchors.sh.
#   2. Weakened-test gate — a push that changes protected paths AND the
#      calibration material (golden set, rubric) in one go is the classic
#      false-completion pattern; blocked, land them separately. The invariant
#      registry and its exceptions are calibration material too.
#   3. State invariants — when the push touches INVARIANT_PATHS, every invariant
#      in scripts/invariants/registry.tsv must hold over the WHOLE tree (code, no
#      LLM, no anchor); a check that cannot run blocks.
#   4. Grade freshness — the marker must exist and its fingerprint must match
#      the current protected-path state (content-based, not mtime: `touch`
#      can't forge it, reverts invalidate it).
#
# Fail-closed principle: whenever the outgoing set cannot be determined (no
# upstream, no origin/HEAD, unreadable git state), the hook treats EVERY tracked
# protected file as outgoing and demands a grade. An undeterminable diff used to
# mean "nothing changed" — which silently disabled the whole gate on any repo
# freshly `git init`ed from this template.
# The same holds one level up: if scripts/harness.conf cannot be loaded, a push
# is blocked rather than waved through (non-push commands are unaffected, and
# the anchor guard keeps working from its defaults).
set -uo pipefail

payload=$(cat)
command=$(printf '%s' "$payload" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tool_input",{}).get("command",""))' 2>/dev/null || true)

# Loading the harness is best-effort HERE and mandatory before the push gates below.
# The split matters: a missing config must not block `ls`, and it must not wave a
# push through either. harness.conf is not a trust anchor, so nothing stops a
# session from deleting it — sourcing it with `|| exit 0` made `rm` a one-command,
# silent, complete bypass of every gate. A partially sourced (syntactically broken)
# file returns non-zero but can still define half its names, so the load is
# confirmed by the name the gate actually needs, not by the exit code alone.
harness_load_error=""
cd "${CLAUDE_PROJECT_DIR:-.}" 2>/dev/null || harness_load_error="cannot enter the project root (CLAUDE_PROJECT_DIR=${CLAUDE_PROJECT_DIR:-unset})"
if [ -z "$harness_load_error" ]; then
  . scripts/harness.conf 2>/dev/null
  [ -n "${PROTECTED_PATHS:-}" ] || harness_load_error="scripts/harness.conf is missing, unreadable or incomplete"
fi

MARKER="${GRADE_MARKER:-.claude/grade-ok}"
RECORD="${GRADE_RECORD:-.claude/last-grade.json}"

# --- Gate 1: anchor integrity -------------------------------------------------
# Any Bash command touching an anchor, other than the canonical script, is
# blocked. The anchors are the harness's trust roots; there is nothing
# legitimate to do to them by hand.
case "$command" in
  *grade-marker.sh*) ;; # canonical path — /review's record + stamp
  *grade-ok*|*last-grade.json*)
    {
      echo "BLOCKED: $MARKER / $RECORD are the harness trust anchors and are never touched by hand."
      echo "They are written only by 'scripts/grade-marker.sh' (record → stamp), invoked by /review"
      echo "after a grade with zero [BLOCKER] findings. Run /review instead."
    } >&2
    exit 2
    ;;
esac

# Only gate pushes beyond this point.
case "$command" in
  *"git push"*) ;;
  *) exit 0 ;;
esac

# A push is about to run and the harness could not be loaded: the gate cannot tell
# what is protected, which is not the same as "nothing is". Fail closed.
if [ -n "$harness_load_error" ]; then
  {
    echo "PUSH BLOCKED: the verification harness could not be loaded — $harness_load_error."
    echo "Without it the gate cannot tell which paths are protected or which rubric applies,"
    echo "so it fails closed rather than assuming this push is ungated."
    echo "Restore the file and retry; 'make test-harness' confirms the gate is healthy again."
  } >&2
  exit 2
fi

# --- outgoing-set resolution ---------------------------------------------------
# Base ref for "committed but not yet pushed", in order of trustworthiness:
#   1. the branch's own upstream          (@{u})
#   2. the remote's default branch        (origin/HEAD)
#   3. conventional fallbacks             (origin/main, origin/master)
# If none resolves, there is no baseline — fail closed.
base=""
if b=$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) && [ -n "$b" ]; then
  base="$b"
else
  for cand in origin/HEAD origin/main origin/master; do
    if git rev-parse --verify --quiet "$cand" >/dev/null 2>&1; then base="$cand"; break; fi
  done
fi

# Everything in the outgoing set: committed ahead of base, staged, unstaged,
# and untracked. With no base, `git ls-files` stands in for "the whole branch is
# outgoing", which is exactly true for a repo that has never pushed.
changed_in() {
  {
    git diff --name-only HEAD -- "$@" 2>/dev/null
    git diff --name-only --cached -- "$@" 2>/dev/null
    if [ -n "$base" ]; then
      git log --name-only --pretty=format: "$base..HEAD" -- "$@" 2>/dev/null
    else
      git ls-files -- "$@" 2>/dev/null
    fi
    git ls-files --others --exclude-standard -- "$@" 2>/dev/null
  } | sed '/^$/d' | sort -u
}

# shellcheck disable=SC2086  # pathspecs are deliberately word-split
changed=$(changed_in $PROTECTED_PATHS)

if [ -z "$changed" ] && [ -z "$base" ]; then
  # Belt for the pathological case: no base AND ls-files empty (e.g. protected
  # paths untracked). Anything under the protected roots still demands a grade.
  # shellcheck disable=SC2086
  changed=$(find $PROTECTED_PATHS -type f 2>/dev/null | sed '/^$/d' | sort -u)
fi

# Invariants have their own trigger: INVARIANT_PATHS may reach past the protected
# paths (the docs invariants watch docs/ and every path a doc names), and a push
# touching only those still has a state to check — just no grade to demand.
# shellcheck disable=SC2086
inv_changed=$(changed_in ${INVARIANT_PATHS:-$PROTECTED_PATHS})

[ -z "$changed" ] && [ -z "$inv_changed" ] && exit 0

# --- Gate 2: weakened-test gate ------------------------------------------------
# Only a push that changes the product can weaken its own tests.
# shellcheck disable=SC2086
calibration=""
[ -n "$changed" ] && calibration=$(changed_in $CALIBRATION_PATHS)
# Dropping a waiver is a tightening, not a weakening: when the waivers file only
# LOST rows against the baseline, it may travel with the product fix that made
# them stale (check_invariants.py fails on a stale waiver, so the fix push would
# otherwise deadlock). Any added or edited row still counts. With no baseline
# the edit cannot be read as deletion-only, so it stays calibration (fail closed).
WAIVERS_FILE="scripts/invariants/exceptions.tsv"
if [ -n "$base" ] && printf '%s\n' "$calibration" | grep -qxF "$WAIVERS_FILE"; then
  numstat=$(git diff --numstat "$base" -- "$WAIVERS_FILE" 2>/dev/null)
  if [ -n "$numstat" ] && [ "$(printf '%s' "$numstat" | cut -f1)" = "0" ]; then
    calibration=$(printf '%s\n' "$calibration" | grep -vxF "$WAIVERS_FILE")
  fi
fi
if [ -n "$calibration" ]; then
  {
    echo "PUSH BLOCKED: calibration material modified alongside protected paths in the same push:"
    echo "$calibration" | sed 's/^/  /'
    echo "Changing the product and weakening its tests/rubric in one change is the"
    echo "false-completion pattern this harness exists to catch. Land the calibration"
    echo "change separately (via /checkpoint + 'make replay'), then push the product change."
  } >&2
  exit 2
fi

# --- Gate 3: state invariants ------------------------------------------------
# Deterministic, cheap, and runs before the grade check (a violation makes a
# re-grade wasted). Triggered by a change under INVARIANT_PATHS, then checks the
# WHOLE tree, not the outgoing files: an invariant is a property of the state, and
# "the violation sits in a file this push did not touch" is the twin shape it
# exists for. Fail-closed: a missing checker or a check that cannot run blocks.
if [ -n "${INVARIANT_CHECK:-}" ] && [ -n "$inv_changed" ]; then
  inv_rc=0
  if [ ! -r "$INVARIANT_CHECK" ]; then
    inv_out="the checker ($INVARIANT_CHECK) is missing or unreadable"; inv_rc=2
  else
    inv_out=$(python3 "$INVARIANT_CHECK" 2>&1) || inv_rc=$?
  fi
  if [ "$inv_rc" -ne 0 ]; then
    {
      if [ "$inv_rc" -eq 1 ]; then
        echo "PUSH BLOCKED: a state invariant does not hold (scripts/invariants/registry.tsv):"
      else
        echo "PUSH BLOCKED: the invariant check could not run — failing closed:"
      fi
      echo "$inv_out" | sed 's/^/  /'
      echo "The check covers the whole tree, not only this push: a violation in a file you did"
      echo "not touch is the twin/consumer shape this gate exists for. Fix the state, or — if the"
      echo "deviation is intentional — declare it in scripts/invariants/exceptions.tsv with a"
      echo "reason, in its own push (the registry is calibration material). A stale waiver is"
      echo "dropped in the same push: removing rows is a tightening and passes the calibration gate."
    } >&2
    exit 2
  fi
fi

# --- Gate 4: grade freshness ---------------------------------------------------
# Nothing under the protected paths is outgoing: the invariants were the whole job.
[ -z "$changed" ] && exit 0
bash scripts/grade-marker.sh check
case $? in
  0) ;;
  1)
    {
      echo "PUSH BLOCKED: changes under the protected paths ($PROTECTED_PATHS) are not graded."
      echo "Changed: $(echo "$changed" | tr '\n' ' ')"
      [ -n "$base" ] || echo "(no upstream/origin baseline — the whole branch is treated as outgoing)"
      echo "Run /review — it records findings, then stamps the marker on zero [BLOCKER]s."
    } >&2
    exit 2
    ;;
  2)
    {
      echo "PUSH BLOCKED: the protected paths no longer match the state that was graded"
      echo "(the marker fingerprint is stale — files changed after the last /review)."
      echo "Re-run /review to grade the current state."
    } >&2
    exit 2
    ;;
  *)
    {
      echo "PUSH BLOCKED: the harness could not fingerprint the protected paths"
      echo "($PROTECTED_PATHS — missing path or unreadable file? see scripts/harness.conf)."
      echo "Failing closed: fix the configuration, then re-run /review."
    } >&2
    exit 2
    ;;
esac

exit 0
