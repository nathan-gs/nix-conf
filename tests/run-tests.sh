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

echo "=== test-ha-state-class.nix ==="
if nix eval --impure --expr "let flake = builtins.getFlake \"${REPO_ROOT}\"; in import ${REPO_ROOT}/tests/test-ha-state-class.nix { lib = flake.inputs.nixpkgs.lib; haConfig = flake.nixosConfigurations.nhtpc.config.services.home-assistant.config; }" >/dev/null; then
  echo "  PASS: HA state_class tests"
else
  echo "  FAIL: HA state_class tests" >&2
  FAILED=$(( FAILED + 1 ))
fi

echo "=== test-solar-forecast ==="
if nix build --no-link "${REPO_ROOT}#checks.x86_64-linux.solar-forecast"; then
  echo "  PASS: solar-forecast tests"
else
  echo "  FAIL: solar-forecast tests" >&2
  FAILED=$(( FAILED + 1 ))
fi

echo "=== test-photoprism-ha-auth ==="
if nix build --no-link "${REPO_ROOT}#checks.x86_64-linux.photoprism-ha-auth"; then
  echo "  PASS: photoprism-ha-auth tests"
else
  echo "  FAIL: photoprism-ha-auth tests" >&2
  FAILED=$(( FAILED + 1 ))
fi

echo "=== test-nginx-config ==="
if nix build --no-link "${REPO_ROOT}#checks.x86_64-linux.nginx-config"; then
  echo "  PASS: nginx-config test"
else
  echo "  FAIL: nginx-config test" >&2
  FAILED=$(( FAILED + 1 ))
fi

if (( FAILED > 0 )); then
  echo "FAILED: ${FAILED} test suite(s) failed" >&2
  exit 1
fi
echo "ALL TEST SUITES PASSED"
