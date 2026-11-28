#!/usr/bin/env bash
# Golden-set replay — the calibration layer. Feeds each fixture to a headless
# grader (`claude -p`) and checks the expected finding is still produced.
#
# Three sets, three different jobs (scripts/harness.conf: GOLDEN_SETS):
#   held-in   — written alongside the rule it checks; drives rule authoring
#   held-out   — a surface NEVER consulted while writing a rule; the only honest
#                answer to "does this rubric generalize?". Accept a rubric change
#                only if held-in improves and held-out does not regress.
#   clean      — must produce ZERO findings. Without it the run measures recall
#                only, and a rubric that flags everything scores a perfect
#                catch-rate. This is the precision half.
#
# Two instruments beyond pass/fail:
#   --tiers    grade with the pinned model AND the cheap one. A rule only the
#              cheap tier needs is a rule the frontier model already knows.
#   --ablate   grade with NO rubric at all. Anything still caught is redundant to
#              model priors — dead weight with a decay curve, not earned signal.
#
# Repeated sampling (--samples N, default REPLAY_SAMPLES): an LLM verdict is one
# draw, and a single PASS on a fixture the rubric catches half the time records a
# coin flip as evidence. Each fixture is graded N times; it PASSES only if all N
# samples hold (pass^k — the reliability read, not the demo one), FLAKY if some
# do, MISS if none. A 70%-per-sample rule passes all 5 samples ~17% of the time,
# so flakiness is the number that says a rule is not yet load-bearing.
#
# Runs are appended to $TELEMETRY_DIR/replay.jsonl; per-set rates are compared
# against the committed baseline ($GOLDEN_BASELINE) so a regression is loud.
#
#   bash scripts/replay.sh [--set held-in|held-out|clean|all] [--model ID]
#                          [--samples N] [--tiers] [--ablate] [--update-baseline] [-q]
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
. scripts/harness.conf

SET_ARG="all"; MODEL="${GRADER_MODEL:-}"; SAMPLES="${REPLAY_SAMPLES:-3}"; TIERS=0; ABLATE=0; UPDATE_BASELINE=0; QUIET=0
while [ $# -gt 0 ]; do
  case "$1" in
    --set)              SET_ARG="${2:?--set needs a value}"; shift 2 ;;
    --model)            MODEL="${2:?--model needs a value}"; shift 2 ;;
    --samples)          SAMPLES="${2:?--samples needs a value}"; shift 2 ;;
    --tiers)            TIERS=1; shift ;;
    --ablate)           ABLATE=1; shift ;;
    --update-baseline)  UPDATE_BASELINE=1; shift ;;
    -q|--quiet)         QUIET=1; shift ;;
    -h|--help)          sed -n '2,37p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 64 ;;
  esac
done

case "$SAMPLES" in ''|*[!0-9]*|0) echo "--samples must be a positive integer, got '$SAMPLES'" >&2; exit 64 ;; esac

# A finding is a severity-tagged line; a clean grade says so in the instructed words.
FINDING_RE='\[(BLOCKER|WARNING|CAVEAT)\]'
CLEAN_SENTINEL="NO FINDINGS"

[ -f "$RUBRIC" ] || { echo "missing $RUBRIC" >&2; exit 1; }
command -v claude >/dev/null 2>&1 || { echo "the 'claude' CLI is not on PATH" >&2; exit 1; }

GOLDEN_ROOT="${GOLDEN_ROOT:-tests/golden}"
GOLDEN_SETS="${GOLDEN_SETS:-held-in held-out clean}"
BASELINE="${GOLDEN_BASELINE:-tests/golden/baseline.json}"
STORE_DIR="${TELEMETRY_DIR:-.claude/telemetry}"

case "$SET_ARG" in
  all) SETS="$GOLDEN_SETS" ;;
  *)   SETS="$SET_ARG" ;;
esac

# Tamper disclosure: a catch-rate computed against uncommitted fixtures or an
# uncommitted rubric is not comparable to the committed baseline — say so up
# front, so a claimed "N/N" always carries the caveat.
# shellcheck disable=SC2086
dirty=$(git status --porcelain -- $CALIBRATION_PATHS 2>/dev/null)
if [ -n "$dirty" ]; then
  echo "NOTE: uncommitted changes to calibration material — this catch-rate is"
  echo "provisional, not the committed baseline:"
  echo "$dirty" | sed 's/^/  /'
  echo
fi

RUBRIC_SHA=$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest()[:16])' "$RUBRIC")

# grade <case_file> <label> <model> <use_rubric:0|1> — echo the grader's output.
grade() {
  local case_file="$1" label="$2" model="$3" use_rubric="$4" prompt
  if [ "$use_rubric" = "1" ]; then
    prompt="You are a reviewer. Grade the material below against the following conventions. Report findings only, one per line, in the format: [SEVERITY] rule — detail. A violation carrying an inline '# reason:' justification is not silently accepted: report it as [CAVEAT] rule — detail — stated reason. If the material violates nothing, reply exactly: NO FINDINGS. Do not list passing rules.

=== CONVENTIONS ===
$(cat "$RUBRIC")

=== MATERIAL (${label}) ===
$(cat "$case_file")"
  else
    # Ablation: no rubric, only the reporting format. Whatever comes back is what
    # the model knows on its own — i.e. what the rubric does not need to say.
    prompt="You are a reviewer. Report any problems you find in the material below, one per line, in the format: [SEVERITY] rule — detail. If you find nothing worth reporting, reply exactly: NO FINDINGS. Do not list things that are fine.

=== MATERIAL (${label}) ===
$(cat "$case_file")"
  fi
  # Execution and evaluation are separate outcomes. Plain-text output made them
  # one: an empty reply or "Not logged in" carried no finding line, so a clean
  # fixture scored PASS on a grader that never ran. The JSON envelope says
  # whether the run succeeded; anything short of a non-empty successful result
  # returns 1 with the reason on stderr, and the caller records ERROR.
  local raw rc
  raw=$(claude -p --output-format json --model "$model" "$prompt" 2>/dev/null); rc=$?
  printf '%s' "$raw" | python3 -c '
import json, sys
rc = int(sys.argv[1])
raw = sys.stdin.read()
try:
    d = json.loads(raw)
except ValueError:
    d = None
if not isinstance(d, dict):
    sys.exit(f"exit {rc}, not a JSON result: {raw.strip()[:120]!r}")
text = d.get("result")
if rc != 0 or d.get("is_error") or d.get("subtype") != "success":
    sys.exit("exit %d, is_error=%s, subtype=%s: %r" % (rc, d.get("is_error"), d.get("subtype"), str(text)[:120]))
if not isinstance(text, str) or not text.strip():
    sys.exit("empty result")
sys.stdout.write(text)
' "$rc"
}

# matched <output> <expected_pattern_or_NONE> — 0 if the fixture's expectation holds.
matched() {
  local out="$1" want="$2"
  if [ "$want" = "NONE" ]; then
    # Precision fixture: no finding line may appear, AND the grader must say so
    # in the instructed words — silence is not a clean grade.
    ! printf '%s' "$out" | grep -qE "$FINDING_RE" && printf '%s' "$out" | grep -qF "$CLEAN_SENTINEL"
  else
    # Per finding line, not the whole output: a key that matched anywhere let
    # prose ("the password is read from env, fine") score as a catch.
    # scripts/lint_golden_keys.py keeps keys anchored to that shape.
    printf '%s\n' "$out" | grep -E "$FINDING_RE" | grep -qE "$want"
  fi
}

results_json="["
first_row=1
overall_miss=0
overall_error=0
ERR_FILE=$(mktemp "${TMPDIR:-/tmp}/replay-err.XXXXXX"); trap 'rm -f "$ERR_FILE"' EXIT
declare -a set_names=() set_pass=() set_total=() set_flaky=() set_hits=() set_draws=()

for gset in $SETS; do
  dir_set="$GOLDEN_ROOT/$gset"
  [ -d "$dir_set" ] || { echo "SKIP set '$gset' (no $dir_set)"; continue; }

  echo "── $gset"
  s_pass=0; s_total=0; s_flaky=0; s_hits=0; s_draws=0

  for dir in "$dir_set"/*/; do
    [ -d "$dir" ] || continue
    name=$(basename "$dir")
    label="$gset/$name"
    case_file=$(find "$dir" -maxdepth 1 -name 'case.*' | head -1)

    if [ -z "$case_file" ] || [ ! -f "$dir/expected.txt" ]; then
      echo "MISS  $label — incomplete fixture (need case.<ext> + expected.txt)"
      s_total=$((s_total+1)); overall_miss=$((overall_miss+1)); continue
    fi
    want=$(tr -d '\r' < "$dir/expected.txt" | sed '/^[[:space:]]*$/d' | head -1)
    if [ -z "$want" ]; then
      # An empty expectation used to match everything and PASS silently.
      echo "MISS  $label — empty expected.txt (use a regex, or the literal NONE)"
      s_total=$((s_total+1)); overall_miss=$((overall_miss+1)); continue
    fi

    # pass^k: N independent samples; the fixture passes only if every one holds.
    hits=0; errs=0; first_bad=""
    for _i in $(seq 1 "$SAMPLES"); do
      if ! out=$(grade "$case_file" "$label" "$MODEL" 1 2>"$ERR_FILE"); then
        echo "ERROR $label — grader did not produce a result: $(cat "$ERR_FILE")"
        errs=$((errs+1)); continue
      fi
      if matched "$out" "$want"; then hits=$((hits+1))
      elif [ -z "$first_bad" ]; then first_bad="$out"; fi
    done
    if [ "$errs" -gt 0 ]; then
      # Not a miss and not a pass: the grader did not run. Kept out of the rates.
      overall_error=$((overall_error+errs)); continue
    fi
    s_total=$((s_total+1))
    if [ "$hits" -eq "$SAMPLES" ]; then
      verdict=pass; s_pass=$((s_pass+1)); echo "PASS  $label  ($hits/$SAMPLES)"
    else
      overall_miss=$((overall_miss+1))
      if [ "$hits" -gt 0 ]; then verdict=flaky; s_flaky=$((s_flaky+1)); tag="FLAKY"
      else verdict=miss; tag="MISS "; fi
      echo "$tag $label  ($hits/$SAMPLES) — expected /$want/, a failing sample:"
      printf '%s\n' "$first_bad" | sed 's/^/      /' | head -8
    fi
    s_hits=$((s_hits+hits)); s_draws=$((s_draws+SAMPLES))

    # --- optional probes ------------------------------------------------------
    cheap_caught="null"; ablate_caught="null"
    if [ "$TIERS" = "1" ] && [ -n "${GRADER_MODEL_CHEAP:-}" ]; then
      if ! out_probe=$(grade "$case_file" "$label" "$GRADER_MODEL_CHEAP" 1 2>"$ERR_FILE"); then
        echo "ERROR $label (cheap tier) — $(cat "$ERR_FILE")"; overall_error=$((overall_error+1))
      elif matched "$out_probe" "$want"; then cheap_caught=true; else cheap_caught=false; fi
    fi
    if [ "$ABLATE" = "1" ] && [ "$gset" != "clean" ]; then
      # Ablation is meaningless for clean fixtures: with no rubric a model has
      # nothing to be silent about, so "findings" there measure nothing.
      #
      # Judged by the SAME bar as the rubric run — the fixture's key, not "any
      # finding appeared": fixtures are deliberately broken, so an unaided reviewer
      # emits *some* finding almost always, which marked every rule REDUNDANT.
      # Probes are one sample each: they classify rules, they do not set rates.
      if ! out_probe=$(grade "$case_file" "$label" "$MODEL" 0 2>"$ERR_FILE"); then
        echo "ERROR $label (no rubric) — $(cat "$ERR_FILE")"; overall_error=$((overall_error+1))
      elif matched "$out_probe" "$want"; then ablate_caught=true; else ablate_caught=false; fi
    fi

    [ "$first_row" = "1" ] || results_json+=","
    first_row=0
    results_json+=$(python3 -c '
import json,sys
row = {"set":sys.argv[1],"fixture":sys.argv[2],"verdict":sys.argv[3],
       "hits":int(sys.argv[6]),"samples":int(sys.argv[7]),
       "cheap_caught":json.loads(sys.argv[4]),
       "caught_without_rubric":json.loads(sys.argv[5])}
# A failing sample is kept: it is the evidence scripts/audit_answer_keys.py needs
# to decide whether the grader or the key was wrong.
if sys.argv[3] != "pass":
    row["output"] = sys.argv[8][:4000]
print(json.dumps(row))' \
      "$gset" "$name" "$verdict" "$cheap_caught" "$ablate_caught" "$hits" "$SAMPLES" "$first_bad")
  done

  echo "      $gset: pass^$SAMPLES ${s_pass}/${s_total}  (flaky $s_flaky, per-sample ${s_hits}/${s_draws})"
  echo
  set_names+=("$gset"); set_pass+=("$s_pass"); set_total+=("$s_total")
  set_flaky+=("$s_flaky"); set_hits+=("$s_hits"); set_draws+=("$s_draws")
done
results_json+="]"

# --- report, baseline comparison, run log --------------------------------------
# A run with any grader error measured nothing reliable: the rates would mix
# graded fixtures with skipped ones. No baseline, no run log, non-zero exit.
if [ "$overall_error" -gt 0 ]; then
  echo "INVALID RUN: $overall_error grader call(s) failed (not logged in? network? quota?)."
  echo "No baseline written, nothing appended to the run log. Fix the grader and re-run."
  exit 2
fi

sets_json=$(python3 - "${set_names[@]:-}" <<'EOF'
import json, sys
names = sys.argv[1:]
print(json.dumps(names))
EOF
)
pass_json=$(printf '%s\n' "${set_pass[@]:-}" | python3 -c 'import json,sys;print(json.dumps([int(x) for x in sys.stdin.read().split()]))')
total_json=$(printf '%s\n' "${set_total[@]:-}" | python3 -c 'import json,sys;print(json.dumps([int(x) for x in sys.stdin.read().split()]))')
extra_json=$(python3 -c 'import json,sys; f,h,d=(sys.argv[1].split(),sys.argv[2].split(),sys.argv[3].split()); print(json.dumps([{"flaky":int(a),"hits":int(b),"draws":int(c)} for a,b,c in zip(f,h,d)]))' \
  "${set_flaky[*]:-}" "${set_hits[*]:-}" "${set_draws[*]:-}")

RESULTS="$results_json" SETS_J="$sets_json" PASS_J="$pass_json" TOTAL_J="$total_json" EXTRA_J="$extra_json" SAMPLES="$SAMPLES" \
MODEL="$MODEL" CHEAP="${GRADER_MODEL_CHEAP:-}" RUBRIC_SHA="$RUBRIC_SHA" \
BASELINE="$BASELINE" STORE_DIR="$STORE_DIR" DIRTY="$dirty" \
TIERS="$TIERS" ABLATE="$ABLATE" UPDATE="$UPDATE_BASELINE" QUIET="$QUIET" python3 - <<'EOF'
import json, os, datetime, pathlib

res    = json.loads(os.environ["RESULTS"])
names  = json.loads(os.environ["SETS_J"])
passes = json.loads(os.environ["PASS_J"])
totals = json.loads(os.environ["TOTAL_J"])
extra  = json.loads(os.environ["EXTRA_J"])
k      = int(os.environ["SAMPLES"])
# "pass" is pass^k: fixtures whose every sample held. flaky/hits/draws keep the
# per-sample read beside it, so a rate that holds only on average is visible.
rates  = {n: {"pass": p, "total": t, **e} for n, p, t, e in zip(names, passes, totals, extra)}

tp, tt = sum(passes), sum(totals)
print(f"catch-rate (pass^{k}): {tp}/{tt}" + ("" if tt else " (no fixtures)"))
for n in names:
    r = rates[n]
    print(f"  {n:<9} {r['pass']}/{r['total']}  flaky {r['flaky']}  per-sample {r['hits']}/{r['draws']}")
flaky = [f"{r['set']}/{r['fixture']} {r['hits']}/{r['samples']}" for r in res if r["verdict"] == "flaky"]
if flaky:
    print("flaky (some samples hold, some do not — the rule is not load-bearing yet):")
    for f in flaky:
        print(f"  {f}")

# --- decay classification (only meaningful with the probes on) ----------------
if os.environ["TIERS"] == "1" or os.environ["ABLATE"] == "1":
    print("\nrule standing per fixture:")
    print(f"  {'fixture':<28} {'pinned':<7} {'cheap':<7} {'no-rubric':<10} verdict")
    for r in res:
        if r["set"] == "clean":
            continue
        pinned = {"pass": "yes", "flaky": f"{r['hits']}/{r['samples']}"}.get(r["verdict"], "NO")
        cheap  = {True: "yes", False: "no", None: "–"}[r["cheap_caught"]]
        abl    = {True: "yes", False: "no", None: "–"}[r["caught_without_rubric"]]
        if r["verdict"] == "flaky":
            verdict = f"FLAKY — fires {r['hits']}/{r['samples']}; not load-bearing yet"
        elif r["verdict"] != "pass":
            verdict = "RUBRIC MISS — the rule does not fire"
        elif r["caught_without_rubric"] is True:
            verdict = "REDUNDANT — the model catches it unaided; decay candidate"
        elif r["cheap_caught"] is False:
            verdict = "FRONTIER-ONLY — calibrated to the top tier, not portable"
        elif r["cheap_caught"] is True:
            verdict = "LOAD-BEARING — needed and portable across tiers"
        else:
            verdict = "load-bearing (run --ablate/--tiers for the full read)"
        print(f"  {r['set']+'/'+r['fixture']:<28} {pinned:<7} {cheap:<7} {abl:<10} {verdict}")

# --- baseline ------------------------------------------------------------------
bpath = pathlib.Path(os.environ["BASELINE"])
regressions = []
if os.environ["UPDATE"] == "1":
    bpath.parent.mkdir(parents=True, exist_ok=True)
    bpath.write_text(json.dumps({
        "updated": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d"),
        "model": os.environ["MODEL"],
        "samples": k,
        "rubric_sha256": os.environ["RUBRIC_SHA"],
        "sets": rates,
    }, indent=1) + "\n")
    print(f"\nbaseline updated -> {bpath}")
elif bpath.exists():
    try:
        base = json.loads(bpath.read_text())
        print(f"\nbaseline ({base.get('updated','?')}, model {base.get('model','?')}):")
        base_model = base.get("model")
        if base_model and base_model != os.environ["MODEL"]:
            print(f"  ! baseline was graded by '{base_model}', this run by '{os.environ['MODEL']}' —")
            print("    the deltas below mix a rubric change with a model change and attribute")
            print("    neither. Re-run 'make accept-rubric' on the current pin before reading them.")
        if base.get("samples", 1) != k:
            print(f"  ! baseline was pass^{base.get('samples', 1)}, this run is pass^{k} — a stricter k")
            print("    lowers the rate with no rubric change. Re-run 'make accept-rubric' at this k.")
        for n in names:
            b = base.get("sets", {}).get(n)
            if not b:
                print(f"  {n:<9} no baseline entry")
                continue
            now_rate  = rates[n]["pass"]  / rates[n]["total"]  if rates[n]["total"]  else 0
            base_rate = b["pass"] / b["total"] if b["total"] else 0
            delta = "same" if now_rate == base_rate else ("BETTER" if now_rate > base_rate else "REGRESSED")
            print(f"  {n:<9} {rates[n]['pass']}/{rates[n]['total']} vs {b['pass']}/{b['total']}  {delta}")
            if now_rate < base_rate:
                regressions.append(n)
    except Exception as e:
        print(f"\nbaseline unreadable ({e})")
else:
    print(f"\nno baseline yet — run with --update-baseline to record one at {bpath}")

if regressions:
    print("\nACCEPTANCE RULE: a rubric change is accepted only if held-in improves and "
          "held-out does not regress.")
    print("Regressed set(s): " + ", ".join(regressions) + " -> do not land this rubric change.")

# --- durable run log -----------------------------------------------------------
store = pathlib.Path(os.environ["STORE_DIR"])
store.mkdir(parents=True, exist_ok=True)
with (store / "replay.jsonl").open("a") as fh:
    fh.write(json.dumps({
        "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "model": os.environ["MODEL"],
        "samples": k,
        "cheap_model": os.environ["CHEAP"] if os.environ["TIERS"] == "1" else None,
        "ablation": os.environ["ABLATE"] == "1",
        "rubric_sha256": os.environ["RUBRIC_SHA"],
        "dirty_calibration": bool(os.environ["DIRTY"].strip()),
        "sets": rates,
        "fixtures": res,
    }, ensure_ascii=False) + "\n")

raise SystemExit(1 if regressions else 0)
EOF
baseline_rc=$?

[ "$overall_miss" -eq 0 ] || exit 1
exit $baseline_rc
