#!/usr/bin/env bash
# Entry point used by the shared Gate PR (camillobucciarelli/officina).
# Receives `--exclude-tags golden` or `--tags golden` and forwards it.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Fresh order on every run, see "Test order must not matter" in AGENTS.md.
flutter test --test-randomize-ordering-seed=random "$@"

# The vendored kdbx package has its own suite and no goldens.
if [[ "$*" != "--tags golden" ]]; then
  cd packages/kdbx
  dart pub get
  dart test
fi
