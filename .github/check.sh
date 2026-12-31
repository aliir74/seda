#!/usr/bin/env bash
# usage: .github/check.sh [lint]   lint only, or every check that needs no simulator
set -euo pipefail
cd "$(dirname "$0")/.."
git ls-files -z '*.swift' | xargs -0 xcrun swift-format lint --strict
[[ "${1:-}" == lint ]] && exit 0
python3 scripts/check-type-coverage.py
./scripts/check-ui-colors.sh
./scripts/check-mic-sharing.sh
python3 .github/test_coverage_gate.py
swift build -c release -Xswiftc -warnings-as-errors
./scripts/check-coverage.sh
python3 .github/coverage_gate.py export coverage-summary.json
python3 .github/coverage_gate.py check coverage-summary.json
