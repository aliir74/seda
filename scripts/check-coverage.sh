#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT_DIR}"

MIN_TESTABLE_LINE_COVER="${MIN_TESTABLE_LINE_COVER:-90.0}"
MIN_OVERALL_LINE_COVER="${MIN_OVERALL_LINE_COVER:-85.0}"

swift test --disable-xctest --enable-swift-testing --enable-code-coverage -Xswiftc -warnings-as-errors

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

hardware_shims = {
    "Sources/SedaCore/Audio/AudioCaptureCoordinator.swift",
    "Sources/SedaCore/Audio/CoreAudioTapCapture.swift",
}

overall_covered = overall_count = 0
testable_covered = testable_count = 0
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
    if rel not in hardware_shims:
        testable_covered += cov
        testable_count += cnt
        if rel.startswith("Sources/SedaUI/"):
            ui_covered += cov
            ui_count += cnt
        elif rel.startswith("Sources/SedaCore/"):
            core_covered += cov
            core_count += cnt

overall_pct = (overall_covered / overall_count * 100.0) if overall_count else 0.0
testable_pct = (testable_covered / testable_count * 100.0) if testable_count else 0.0
core_pct = (core_covered / core_count * 100.0) if core_count else 0.0
ui_pct = (ui_covered / ui_count * 100.0) if ui_count else 0.0

print(f"SedaCore testable line coverage : {core_pct:.2f}% ({core_covered}/{core_count})")
print(f"SedaUI   testable line coverage : {ui_pct:.2f}% ({ui_covered}/{ui_count})")
print(f"Combined testable line coverage : {testable_pct:.2f}% ({testable_covered}/{testable_count}) [gate >= {min_testable:.1f}%]")
print(f"Overall repo line coverage      : {overall_pct:.2f}% ({overall_covered}/{overall_count}) [gate >= {min_overall:.1f}%]")

failed = False
if testable_pct < min_testable:
    print(f"FAIL: Testable line coverage {testable_pct:.2f}% < {min_testable:.1f}%", file=sys.stderr)
    failed = True
if overall_pct < min_overall:
    print(f"FAIL: Overall line coverage {overall_pct:.2f}% < {min_overall:.1f}%", file=sys.stderr)
    failed = True
if failed:
    sys.exit(1)
print("PASS: Coverage gates satisfied.")
PY
