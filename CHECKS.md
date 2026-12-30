# Repository checks

Run `bash .github/check.sh` on macOS with Xcode and Python 3. Use `bash .github/check.sh lint` for formatting only.

- Swift Format checks every tracked Swift file against `.swift-format`.
- The release build and the tests treat compiler warnings as errors.
- `coverage_gate.py` requires 100% of executable lines and functions in every file under `Sources`, including the audio capture code and `SedaApp`. It merges all test bundles with the app binary. A file with no data fails.

CI builds once. The `quality` job reads the report from `Unit + UI Test Coverage`. The 85% and 90% floors in `scripts/check-coverage.sh` stay in place.

Swift emits no branch counters. The gate prints regions, the closest measure, and does not enforce them. The type check counts escape hatches with a pattern. It is not a compiler measure of type coverage. Shell and Python scripts have no coverage.
