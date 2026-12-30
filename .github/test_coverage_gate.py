import io
import json
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import coverage_gate as gate

from coverage_gate import ROOT, add_xcode, check, missed


def summary(lines, functions=(1, 1), branches=(0, 0), regions=(1, 1)):
    names = ("lines", "functions", "branches", "regions")
    return {n: {"covered": c, "count": t} for n, (c, t) in zip(names, (lines, functions, branches, regions))}


class GateTests(unittest.TestCase):
    def test_preview_requires_demo_screens_and_instrumentation(self):
        with TemporaryDirectory() as folder, patch.object(gate.subprocess, "run") as launch:
            home = Path(folder)
            app, tests = home / "SedaApp", home / "tests.profdata"
            screens = home / "screens"
            screens.mkdir()
            with self.assertRaises(FileNotFoundError):
                gate.preview_profile(app, home, tests)
            self.assertEqual(launch.call_args.args[0], [str(app), "--render-preview", str(screens), "--demo"])
            env = launch.call_args.kwargs["env"]
            for key in ("HOME", "CFFIXED_USER_HOME"):
                self.assertEqual(env[key], str(home))
            for name in gate.PREVIEWS:
                (screens / f"{name}.png").write_bytes(b"\x89PNG\r\n\x1a\nIEND\xaeB`\x82")
            with self.assertRaisesRegex(SystemExit, "No coverage profile"):
                gate.preview_profile(app, home, tests)
            raw = Path(env["LLVM_PROFILE_FILE"])
            raw.write_bytes(b"profile")
            launch.return_value.returncode = 1
            launch.return_value.stderr = b"--render-preview requires demo data and a writable output directory"
            with patch.object(gate, "run") as merge:
                result = gate.preview_profile(app, home, tests)
                missing, blocked = launch.call_args_list[-2:]
                self.assertEqual(missing.args[0], [str(app), "--render-preview", "--demo"])
                self.assertEqual(blocked.args[0], [str(app), "--render-preview", str(home / "blocked"), "--demo"])
                for call, name in ((missing, "missing"), (blocked, "blocked")):
                    self.assertEqual(call.kwargs["env"]["LLVM_PROFILE_FILE"], str(home / f"{name}.profraw"))
                self.assertEqual(merge.call_args.args[-6:], (
                    str(tests), str(raw), str(home / "missing.profraw"), str(home / "blocked.profraw"), "-o", str(result)
                ))
            (screens / "settings.png").write_bytes(b"truncated")
            with self.assertRaisesRegex(SystemExit, "Invalid preview: settings"):
                gate.preview_profile(app, home, tests)

    @patch.object(gate, "preview_profile", return_value=Path("combined.profdata"))
    def test_export_and_check_require_every_tracked_file(self, preview):
        with TemporaryDirectory() as folder:
            products = Path(folder)
            output = products / "summary.json"
            codecov = products / "codecov/report.json"
            with patch.object(gate, "run", return_value=str(codecov)):
                with self.assertRaisesRegex(SystemExit, "Missing instrumented binaries"):
                    gate.export(output)
            bundle = products / "Suite.xctest/Contents/MacOS/Suite"
            bundle.parent.mkdir(parents=True)
            bundle.touch()
            (products / gate.SETTINGS["app"]).touch()
            item = {"filename": str(ROOT / "A.swift"), "summary": summary((1, 1)), "segments": []}
            llvm = json.dumps({"data": [{"files": [item]}]})
            with patch.object(gate, "run", side_effect=[str(codecov), llvm]) as run:
                with patch("sys.argv", ["gate", "export", str(output)]):
                    gate.main()
                preview.assert_called_once()
                self.assertIn("-instr-profile=combined.profdata", run.call_args.args)
                self.assertIn(f"-object={products / gate.SETTINGS['app']}", run.call_args.args)
            with patch("sys.argv", ["gate", "check", str(output)]), redirect_stdout(io.StringIO()) as log:
                with patch.object(gate, "run", return_value="A.swift\0"):
                    gate.main()
                self.assertIn("PASS: 1 files", log.getvalue())
                with patch.object(gate, "run", return_value="A.swift\0B.swift\0"):
                    with self.assertRaisesRegex(SystemExit, "B.swift: missing instrumentation"):
                        gate.main()
                self.assertIn("1 of 2 files unmeasured", log.getvalue())

    def test_full_coverage_passes(self):
        self.assertEqual(check({"A.swift": summary((3, 3))}, ["A.swift"]), [])

    def test_each_gap_fails(self):
        cases = {
            "lines 2/3": summary((2, 3)),
            "functions 0/1": summary((3, 3), functions=(0, 1)),
            "branches 1/2": summary((3, 3), branches=(1, 2)),
            "regions 1/2": summary((3, 3), regions=(1, 2)),
            "no line data": summary((0, 0)),
        }
        for message, data in cases.items():
            with self.subTest(message):
                self.assertEqual(check({"A.swift": data}, ["A.swift"]), [f"A.swift: {message}"])

    def test_incomplete_llvm_data_cannot_pass_as_full_coverage(self):
        for metric in ("functions", "regions"):
            for empty in (None, {"covered": 0, "count": 0}):
                data = summary((3, 3))
                if empty is None:
                    del data[metric]
                else:
                    data[metric] = empty
                with self.subTest(metric=metric, empty=empty):
                    self.assertIn(f"A.swift: no {metric} data", check({"A.swift": data}, ["A.swift"]))
        data = summary((3, 3))
        del data["branches"], data["regions"]
        self.assertIn("A.swift: no regions data", check({"A.swift": data}, ["A.swift"]))

    def test_missing_file_and_empty_list_fail(self):
        self.assertEqual(check({}, ["A.swift"]), ["A.swift: missing instrumentation"])
        self.assertTrue(check({"A.swift": summary((3, 3))}, []))

    def test_names_uncovered_ranges(self):
        segments = [
            [1, 1, 5, True, True, False],
            [3, 1, 0, True, True, False],
            [6, 2, 5, True, False, False],
            [9, 1, 0, True, True, True],
            [10, 1, 0, True, True, False],
            [10, 9, 0, False, False, False],
        ]
        self.assertEqual(missed(segments), "3-6, 10")
        data = summary((2, 3)) | {"missed": "3-6"}
        self.assertEqual(check({"A.swift": data}, ["A.swift"]), ["A.swift: lines 2/3", "    uncovered: 3-6"])

    def test_xcode_report_cannot_hide_a_missing_target(self):
        def target(covered, runs):
            functions = [{"executionCount": runs}]
            path = str(ROOT / "App/A.swift")
            return {"files": [{"path": path, "executableLines": 4, "coveredLines": covered, "functions": functions}]}

        files = {}
        add_xcode({"targets": [target(3, 1), target(0, 0)]}, files)
        self.assertEqual(files["App/A.swift"]["lines"], {"count": 4, "covered": 0})
        self.assertEqual(files["App/A.swift"]["functions"], {"count": 1, "covered": 0})

        llvm = summary((4, 4))
        files = {"App/A.swift": llvm}
        extra = target(5, 1)
        extra["files"][0]["executableLines"] = 10
        add_xcode({"targets": [extra]}, files)
        self.assertEqual(files["App/A.swift"], llvm)


if __name__ == "__main__":
    unittest.main()
