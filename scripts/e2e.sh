#!/bin/bash
# End-to-end check: run each corpus clip through the real-time simulation,
# then re-transcribe the censored output and count any profanity that leaked.
#   scripts/e2e.sh [extra simulate flags, e.g. --delay 1.5]
set -uo pipefail
cd "$(dirname "$0")/.."
[ -f build/corpus/dialog.wav ] || ./scripts/make-test-corpus.sh
swift build -c release --product tonedown-cli 2>&1 | grep -E "error|warning: unre" || true
CLI=.build/release/tonedown-cli

total_leaks=0
for clip in dialog fast noisy clean; do
  in=build/corpus/$clip.wav out=build/corpus/$clip.out.wav
  count() { { $CLI check "$1" --strict || true; } | grep -Eo "Found [0-9]+" | grep -Eo "[0-9]+" || true; }
  before=$(count "$in"); before=${before:-0}
  sim=$($CLI simulate "$in" --strict --quiet --out "$out" "$@")
  after=$(count "$out"); after=${after:-0}
  censored=$(echo "$sim" | grep -Eo "^Censored [0-9]+" | grep -Eo "[0-9]+")
  caught=$(echo "$sim" | grep -Eo "[0-9]+ caught" | grep -Eo "[0-9]+")
  latency=$(echo "$sim" | grep -Eo "median [0-9.]+s, max [0-9.]+s" || echo "-")
  printf "%-7s heard-in-source %2s | censored %2s (in time %2s) | heard-in-output %2s | latency %s\n" \
    "$clip" "$before" "$censored" "$caught" "$after" "$latency"
  total_leaks=$((total_leaks + after))
done
echo "Total profanity audible in outputs: $total_leaks"
