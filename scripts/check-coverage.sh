#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT_DIR}"

MIN_TESTABLE_LINE_COVER="${MIN_TESTABLE_LINE_COVER:-90.0}"
MIN_OVERALL_LINE_COVER="${MIN_OVERALL_LINE_COVER:-85.0}"

# Offscreen AppKit rendering pumps the main run loop. Keep it separate from
# time-limited main-actor tests without relaxing their deadlines.
swift test --disable-xctest --enable-swift-testing --no-parallel --enable-code-coverage -Xswiftc -warnings-as-errors

CODECOV_JSON="$(swift test --disable-xctest --enable-swift-testing --show-codecov-path)"
PRODUCTS_DIR="$(dirname "$(dirname "${CODECOV_JSON}")")"
PROF_DATA="$(dirname "${CODECOV_JSON}")/default.profdata"

python3 - "${PRODUCTS_DIR}" "${PROF_DATA}" "${MIN_TESTABLE_LINE_COVER}" "${MIN_OVERALL_LINE_COVER}" <<'PY'
import glob
import json
import os
import subprocess
import sys

products_dir, prof_data, min_testable, min_overall = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4])

# Older toolchains build one SedaPackageTests.xctest; Swift 6.4+ builds one bundle per test target.
bundles = sorted(glob.glob(os.path.join(products_dir, "*.xctest")))
binaries = [os.path.join(b, "Contents", "MacOS", os.path.basename(b)[: -len(".xctest")]) for b in bundles]
binaries = [b for b in binaries if os.path.exists(b)]
if not binaries:
    sys.exit(f"No test binaries found under {products_dir}")
args = [binaries[0]] + [f"-object={b}" for b in binaries[1:]]

raw = subprocess.check_output(
    ["xcrun", "llvm-cov", "export", *args, f"-instr-profile={prof_data}", "--summary-only"],
    text=True,
)
data = json.loads(raw)
files = data["data"][0]["files"]

# Both historical thresholds now apply to the same complete set of library sources.
minimum = max(min_testable, min_overall)
overall_covered = overall_count = 0
ui_covered = ui_count = 0
core_covered = core_count = 0

for f in files:
    path = f["filename"]
    if "/Sources/" not in path:
        continue
    rel = "Sources/" + path.split("/Sources/", 1)[1]
    lines = f["summary"]["lines"]
    cov, cnt = lines["covered"], lines["count"]
    overall_covered += cov
    overall_count += cnt
    if rel.startswith("Sources/SedaUI/"):
        ui_covered += cov
        ui_count += cnt
    elif rel.startswith("Sources/SedaCore/"):
        core_covered += cov
        core_count += cnt

overall_pct = (overall_covered / overall_count * 100.0) if overall_count else 0.0
core_pct = (core_covered / core_count * 100.0) if core_count else 0.0
ui_pct = (ui_covered / ui_count * 100.0) if ui_count else 0.0

print(f"SedaCore line coverage: {core_pct:.2f}% ({core_covered}/{core_count})")
print(f"SedaUI line coverage: {ui_pct:.2f}% ({ui_covered}/{ui_count})")
print(f"Combined library line coverage: {overall_pct:.2f}% ({overall_covered}/{overall_count}) [gate >= {minimum:.1f}%]")
if not core_count or not ui_count:
    sys.exit("Missing coverage data for SedaCore or SedaUI")
if overall_pct < minimum:
    sys.exit(f"FAIL: Library line coverage {overall_pct:.2f}% < {minimum:.1f}%")
print("PASS: Coverage gates satisfied.")
PY
