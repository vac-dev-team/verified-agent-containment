#!/usr/bin/env bash
# Model-checks formal/host/ResetHandoff.tla: how gateway authority comes back
# after a signed reset (the enforcer's RecreateSandbox and RestoreAuthority, the
# main loop's rebuild, the gateway's uid check). See
# .claude/skills/verify-reset-handoff/SKILL.md.
# Each configuration has an expected outcome: "pass", or the one invariant a
# defect or mutant configuration must violate (which shows the model can see it).
# Needs java, uv and tla2tools.jar (TLA2TOOLS, default /opt/tla/tla2tools.jar).
# Usage: tla_reset_check.sh [OUTPUT.json]   default target/verify/tla-reset-check.json
set -euo pipefail
cd "$(dirname "$0")/.."
report="${1:-target/verify/tla-reset-check.json}"
jar="${TLA2TOOLS:-/opt/tla/tla2tools.jar}"
[ -f "$jar" ] || { echo "tla_reset_check: $jar not found; set TLA2TOOLS" >&2; exit 2; }
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
# config:expected. The first three are the code as it is: any rebuild time
# (all invariants, then the gateway's alone), and a rebuild that finishes inside
# the enforcer's 400 ms wait. The rest must each violate their invariant.
runs=(
  ResetHandoff:pass
  ResetHandoffGateway:pass
  ResetHandoffFastRebuild:pass
  ResetHandoffRetryRebuilds:OnlyTheCurrentGenerationRuns
  ResetHandoffRetryRebuildsGateway:GrantsGoToTheUidInForce
  ResetHandoffLive:NoRebuiltSandboxIsGranted
  ResetHandoffLiveSlow:NoRebuiltSandboxIsGranted
  ResetHandoffSingleFlag:NoGrantBeforeResetFinished
  ResetHandoffStaleGeneration:NoGrantBeforeResetFinished
  ResetHandoffNoEmptyCheck:OnlyTheCurrentGenerationRuns
)
inputs=(formal/host/ResetHandoff.tla); for r in "${runs[@]}"; do inputs+=("formal/host/${r%%:*}.cfg"); done
spec_sha="$(uv run python -c 'import hashlib, pathlib, sys; print(hashlib.sha256(b"".join(pathlib.Path(p).read_bytes().replace(b"\r\n", b"\n") for p in sys.argv[1:])).hexdigest())' "${inputs[@]}")"
results=()
fail=0
for r in "${runs[@]}"; do
  cfg="${r%%:*}"; expected="${r#*:}"
  out="$work/$cfg.out"
  set +e
  # TLC runs from the spec's folder with bare names: on Windows it cannot find a spec named with '/'.
  (cd formal/host && java -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto -deadlock -config "$cfg.cfg" \
    -metadir "$work/meta-$cfg" ResetHandoff.tla) >"$out" 2>&1
  code=$?
  set -e
  violated="$(grep -oE 'Invariant [A-Za-z]+ is violated' "$out" | awk '{print $2}' | head -1 || true)"
  states="$(grep -oE '[0-9]+ distinct states found' "$out" | tail -1 | awk '{print $1}' || true)"
  if [ "$expected" = pass ]; then ok=$([ "$code" = 0 ] && echo true || echo false)
  else ok=$([ "$violated" = "$expected" ] && echo true || echo false); fi
  if [ "$ok" != true ]; then
    fail=1
    echo "tla_reset_check: $cfg expected $expected, got exit $code, violated: ${violated:-none}. Trace:" >&2
    grep -E '^State [0-9]+:' "$out" | sed -E 's/ line [0-9].*//' >&2 || tail -20 "$out" >&2
    cp "$out" "$(dirname "$report")/tla-reset-$cfg.out" 2>/dev/null || { mkdir -p "$(dirname "$report")"; cp "$out" "$(dirname "$report")/tla-reset-$cfg.out"; }
  fi
  printf '%-30s expected: %-30s exit %s, violated: %s, distinct states: %s\n' "$cfg" "$expected" "$code" "${violated:-none}" "${states:-?}"
  results+=("{\"config\":\"$cfg\",\"expected\":\"$expected\",\"exit\":$code,\"violated\":\"${violated}\",\"distinct_states\":${states:-0},\"as_expected\":$ok}")
done
mkdir -p "$(dirname "$report")"
inputs_json="$(printf '"%s",' "${inputs[@]}")"
printf '{"spec":"formal/host/ResetHandoff.tla","inputs":[%s],"sha256":"%s","tlc":"%s","runs":[%s]}\n' \
  "${inputs_json%,}" "$spec_sha" "$(basename "$jar")" "$(IFS=,; echo "${results[*]}")" | uv run python -m json.tool > "$report"
exit "$fail"
