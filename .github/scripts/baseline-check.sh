#!/usr/bin/env bash
# Runs `npm run <script>` and compares what it reports as failing with the baseline committed in
# .github/baseline/<step>.txt (absent means: nothing is expected to fail). The step is green only
# when the two sets are identical: a new failure is a regression, and a failure that disappeared
# means the baseline must shrink in the same pull request, so the file always tells the truth.
#
# The failures are a multiset, never a set: a second error with the same code at the same place, or
# a second FAIL with the same name, is a second line. Both sides are sorted with `LC_ALL=C sort`.
#
# usage: baseline-check.sh <step> <script>
#   step    typecheck | build | test   (how the failures are read from the output)
#   script  the npm script to run
# A failing command that reports nothing readable is itself a failure of the baseline: it is
# recorded as `exit <status> without diagnostics` and must be in the file to pass.
# BASELINE_RECORD=1 prints the failing set instead of comparing (to write the file).
set -uo pipefail

step="$1"
script="$2"
file=".github/baseline/$step.txt"
out="$(mktemp)"
found="$(mktemp)"

npm run "$script" 2>&1 | tee "$out"
status="${PIPESTATUS[0]}"

node -e '
  const fs = require("fs");
  const [, step, status, out] = process.argv;
  const text = fs.readFileSync(out, "utf8").replace(/\u001b\[[0-9;]*m/g, "");
  const found = [];
  if (step === "test") {
    for (const m of text.matchAll(/^\s*FAIL\s+(?:\|[^|]*\|\s+)?(.+?)\s*$/gm)) found.push(m[1]);
  } else {
    for (const m of text.matchAll(/^(?:##\[error\])?([^\s(][^()\n]*)\((\d+),(\d+)\): error (TS\d+)/gm)) {
      found.push(m[1] + ":" + m[2] + ":" + m[3] + " " + m[4]);
    }
  }
  if (found.length === 0 && Number(status) !== 0) found.push("exit " + status + " without diagnostics");
  process.stdout.write(found.join("\n") + (found.length ? "\n" : ""));
' -- "$step" "$status" "$out" | LC_ALL=C sort > "$found"

if [ "${BASELINE_RECORD:-}" = 1 ]; then
  echo "::group::baseline of $step"; cat "$found"; echo "::endgroup::"
  exit 0
fi

if [ "$step" = build ]; then
  # The declaration build (tsup) prints a different subset of the same errors from one run to the
  # next, so it has no baseline of its own: it must fail while the typecheck baseline is not empty
  # (a build that went green is a gone failure: shrink the typecheck baseline in the same pull
  # request), and every diagnostic it prints must be a line of the typecheck baseline.
  typecheck=".github/baseline/typecheck.txt"
  known="$(mktemp)"
  if [ -f "$typecheck" ]; then LC_ALL=C sort "$typecheck" > "$known"; else : > "$known"; fi
  if [ "$status" -eq 0 ]; then
    if [ -s "$known" ]; then
      echo "::error::The build succeeded while $typecheck lists failures: a failure is gone, shrink the baseline in this pull request."
      exit 1
    fi
    echo "The build succeeds and the typecheck baseline is empty."
    exit 0
  fi
  if [ ! -s "$known" ]; then
    echo "::error::The build fails and $typecheck is empty: a new failure."
    exit 1
  fi
  if [ ! -s "$found" ] || grep -qx 'exit [0-9]* without diagnostics' "$found"; then
    echo "::error::The build failed without a readable diagnostic."
    exit 1
  fi
  outside="$(LC_ALL=C sort -u "$found" | LC_ALL=C comm -23 - "$known")"
  if [ -n "$outside" ]; then
    echo "$outside" | sed 's/^/+/'
    echo "::error::The build prints diagnostics that are not in $typecheck (a + line is a new error)."
    exit 1
  fi
  echo "The build fails as the typecheck baseline says, with $(wc -l < "$found") diagnostics, all listed in it."
  exit 0
fi

expected="$(mktemp)"
if [ -f "$file" ]; then LC_ALL=C sort "$file" > "$expected"; else : > "$expected"; fi
if diff -u --label "baseline $file" --label "this run" "$expected" "$found"; then
  echo "The failures of $step are exactly the baseline ($(wc -l < "$found") listed)."
else
  echo "::error::The failures of $step differ from $file (a - line is a failure that is gone: shrink the baseline; a + line is a new failure)."
  exit 1
fi
