#!/bin/sh
# Wrong uses that must not compile. The first line of each case is text the compiler must print.
# Run it from the workspace root. It adds one case at a time to library_tests and removes it again.
probe=library_tests/refused_probe_tests.blood
trap 'rm -f "$probe"' EXIT
bad=0
for case in library_tests/refused/*.txt; do
  want=$(head -n 1 "$case"); tail -n +2 "$case" > "$probe"
  if out=$(blood check 2>&1); then echo "FAIL $case: it compiles"; bad=1
  elif printf '%s' "$out" | grep -qF -- "$want"; then echo "ok   $case"
  else echo "FAIL $case: another error"; printf '%s\n' "$out"; bad=1; fi
done
exit $bad
