#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAILED=0

for t in \
  "${REPO_ROOT}/tests/test-network2mqtt.sh" \
  "${REPO_ROOT}/tests/test-wireguard2mqtt.sh" \
  "${REPO_ROOT}/tests/test-blocky-stats2mqtt.sh" \
  "${REPO_ROOT}/tests/test-server-health2mqtt.sh" \
  "${REPO_ROOT}/tests/test-photoprism-prioritize.sh"; do
  if ! bash "$t"; then
    FAILED=$(( FAILED + 1 ))
  fi
done

echo "=== test-ha-lib.nix ==="
if nix eval --impure --expr "let flake = builtins.getFlake \"${REPO_ROOT}\"; in import ${REPO_ROOT}/tests/test-ha-lib.nix { lib = flake.inputs.nixpkgs.lib; }" >/dev/null; then
  echo "  PASS: lib/ha.nix tests"
else
  echo "  FAIL: lib/ha.nix tests" >&2
  FAILED=$(( FAILED + 1 ))
fi

if (( FAILED > 0 )); then
  echo "FAILED: ${FAILED} test suite(s) failed" >&2
  exit 1
fi
echo "ALL TEST SUITES PASSED"
