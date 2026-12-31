#!/usr/bin/env bash
# Runs every read-only and synthetic gate and prints each command with its output.
# Needs no Mac desktop, no model weights and no network.
#
# Usage:
#   scripts/run-gates.sh            run all gates
#   scripts/run-gates.sh --swift    also run `swift test -j 4` last (slow)
#   scripts/run-gates.sh --list     print the gate commands and exit
#
# Environment:
#   PYTHON   Python to use (default /usr/bin/python3)

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2

PY="${PYTHON:-/usr/bin/python3}"

RUN_SWIFT=0
LIST_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --swift) RUN_SWIFT=1 ;;
    --list) LIST_ONLY=1 ;;
    -h|--help)
      sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

# Each gate: a label, a path or glob that must exist (otherwise SKIP), and the
# command as separate words. Commands are arrays so no shell quoting is needed.
GATE_LABELS=()
GATE_CHECKS=()
GATE_CMDS=()

add_gate() {
  # $1 label, $2 existence check (path or glob relative to ROOT), $3... command words
  GATE_LABELS+=("$1")
  GATE_CHECKS+=("$2")
  shift 2
  GATE_CMDS+=("$(printf '%s\037' "$@")")
}

add_gate "scripts/skydive/test_check.py" \
  "scripts/skydive/test_check.py" \
  "$PY" -IB scripts/skydive/test_check.py

add_gate "scripts/skydive/test_discover.py" \
  "scripts/skydive/test_discover.py" \
  "$PY" -IB scripts/skydive/test_discover.py

add_gate "scripts/tests test_godspeed_paths.py" \
  "scripts/tests/test_godspeed_paths.py" \
  "$PY" -IB scripts/tests/test_godspeed_paths.py

add_gate "Driver bridge" "scripts/tests/test_driver_bridge.py" "$PY" -IB scripts/tests/test_driver_bridge.py
add_gate "Godspeed local review" "scripts/tests/test_local_review.py" "$PY" -IB scripts/tests/test_local_review.py
add_gate "Frozen pointer" "scripts/tests/test_pointer_reference.py" "$PY" -IB scripts/tests/test_pointer_reference.py
add_gate "Sheet and inbox" "scripts/worklist_bench.py" "$PY" -IB scripts/worklist_bench.py --repeats 2

add_gate "scripts/skydive/test_workload.py" \
  "scripts/skydive/test_workload.py" \
  "$PY" -IB scripts/skydive/test_workload.py

add_gate "scripts/skydive/test_vendor_check.py" \
  "scripts/skydive/test_vendor_check.py" \
  "$PY" -IB scripts/skydive/test_vendor_check.py

add_gate "scripts/skydive/test_stage_review.py" \
  "scripts/skydive/test_stage_review.py" \
  "$PY" -IB scripts/skydive/test_stage_review.py

add_gate "integrations/local/test_ranker.py" \
  "integrations/local/test_ranker.py" \
  "$PY" -IB integrations/local/test_ranker.py

add_gate "integrations/local/test_provider_eval.py" \
  "integrations/local/test_provider_eval.py" \
  "$PY" -IB integrations/local/test_provider_eval.py

add_gate "integrations/dexter/test_gesture_probe.py" \
  "integrations/dexter/test_gesture_probe.py" \
  "$PY" -IB integrations/dexter/test_gesture_probe.py

add_gate "scripts/tests test_observation*.py" \
  "scripts/tests/test_observation*.py" \
  "$PY" -IB -m unittest discover -s scripts/tests -p 'test_observation*.py'

add_gate "scripts/tests test_godspeed_observation_capture.py" \
  "scripts/tests/test_godspeed_observation_capture.py" \
  "$PY" -IB -m unittest discover -s scripts/tests -p 'test_godspeed_observation_capture.py'

add_gate "scripts/tests test_ardia*.py" \
  "scripts/tests/test_ardia*.py" \
  "$PY" -IB -m unittest discover -s scripts/tests -p 'test_ardia*.py'

add_gate "scripts/tests test_workflow_session.py" \
  "scripts/tests/test_workflow_session.py" \
  "$PY" -IB -m unittest discover -s scripts/tests -p 'test_workflow_session.py'

add_gate "scripts/tests test_stuck_detector.py" \
  "scripts/tests/test_stuck_detector.py" \
  "$PY" -IB scripts/tests/test_stuck_detector.py

add_gate "scripts/tests test_saved_flows.py" \
  "scripts/tests/test_saved_flows.py" \
  "$PY" -IB -m unittest discover -s scripts/tests -p 'test_saved_flows.py'

add_gate "scripts/tests test_godspeed_appnotes.py" \
  "scripts/tests/test_godspeed_appnotes.py" \
  "$PY" -IB -m unittest discover -s scripts/tests -p 'test_godspeed_appnotes.py'

add_gate "scripts/tests test_godspeed_receipt.py" \
  "scripts/tests/test_godspeed_receipt.py" \
  "$PY" -IB -m unittest discover -s scripts/tests -p 'test_godspeed_receipt.py'

add_gate "scripts/tests test_godspeed_local.py" \
  "scripts/tests/test_godspeed_local.py" \
  "$PY" -IB -m unittest discover -s scripts/tests -p 'test_godspeed_local.py'

add_gate "scripts/tests test_godspeed_taskset.py" \
  "scripts/tests/test_godspeed_taskset.py" \
  "$PY" -IB -m unittest discover -s scripts/tests -p 'test_godspeed_taskset.py'

add_gate "scripts/tests test_godspeed_autoupdate.py" \
  "scripts/tests/test_godspeed_autoupdate.py" \
  "$PY" -IB -m unittest discover -s scripts/tests -p 'test_godspeed_autoupdate.py'

add_gate "scripts/tests test_godspeed_sentinel.py" \
  "scripts/tests/test_godspeed_sentinel.py" \
  "$PY" -IB -m unittest discover -s scripts/tests -p 'test_godspeed_sentinel.py'

if [ "$RUN_SWIFT" -eq 1 ]; then
  add_gate "swift test -j 4" \
    "Package.swift" \
    swift test -j 4
fi

# Splits a stored command back into words. Pathname expansion is off so a
# pattern such as 'test_ardia*.py' stays literal.
words_of() {
  local IFS=$'\037'
  set -f
  # shellcheck disable=SC2206
  WORDS=($1)
  set +f
}

# Prints words shell-quoted, so a copied line runs the same command.
show_words() {
  local out
  out="$(printf '%q ' "$@")"
  printf '%s\n' "${out% }"
}

if [ "$LIST_ONLY" -eq 1 ]; then
  for i in "${!GATE_CMDS[@]}"; do
    words_of "${GATE_CMDS[$i]}"
    show_words "${WORDS[@]}"
  done
  exit 0
fi

NAMES=()
RESULTS=()
FAILURES=0

for i in "${!GATE_CMDS[@]}"; do
  label="${GATE_LABELS[$i]}"
  check="${GATE_CHECKS[$i]}"
  words_of "${GATE_CMDS[$i]}"
  cmdline="$(show_words "${WORDS[@]}")"

  if ! compgen -G "$check" >/dev/null; then
    echo "== $cmdline"
    echo "-- SKIP (missing): $check does not exist yet"
    echo
    NAMES+=("$label")
    RESULTS+=("SKIP")
    continue
  fi

  echo "== $cmdline"
  "${WORDS[@]}"
  rc=$?
  echo "-- exit $rc"
  echo

  NAMES+=("$label")
  if [ "$rc" -eq 0 ]; then
    RESULTS+=("PASS")
  else
    RESULTS+=("FAIL")
    FAILURES=$((FAILURES + 1))
  fi
done

echo "== summary"
printf '%-62s %s\n' "GATE" "RESULT"
printf '%-62s %s\n' "----" "------"
for i in "${!NAMES[@]}"; do
  printf '%-62s %s\n' "${NAMES[$i]}" "${RESULTS[$i]}"
done
echo

if [ "$FAILURES" -gt 0 ]; then
  echo "$FAILURES gate(s) failed."
  exit 1
fi
echo "All run gates passed or were skipped."
exit 0
