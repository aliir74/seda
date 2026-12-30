# Repository checks

Run `bash .github/check.sh` on macOS with Xcode and Python 3. Use `bash .github/check.sh lint` for formatting only.

- Swift Format checks every tracked Swift file against `.swift-format`.
- The release build and the tests treat compiler warnings as errors.
- `coverage_gate.py` requires 100% of executable lines and functions in every file under `Sources`, including the audio capture code and `SedaApp`. It combines the test profiles with a separate offscreen app run using demo meetings. A file with no data fails.

CI builds once. The `quality` job reads the report from `Unit + UI Test Coverage`. `scripts/check-coverage.sh` checks combined line coverage across SedaCore and SedaUI, including both audio capture files. It uses the higher of `MIN_TESTABLE_LINE_COVER` and `MIN_OVERALL_LINE_COVER`, which defaults to 90% with the standard settings. The separate per-file requirement remains 100%.

Swift emits no branch counters. LLVM regions must reach 100% for every source file. The type check counts escape hatches with a pattern. It is not a compiler measure of type coverage. Shell and Python scripts have no coverage.
