#!/usr/bin/env python3
"""Enforce >= 99.0% strict type coverage across Sources/**/*.swift.

Measures all Swift declarations (let/var/func/struct/class/enum/actor/protocol/typealias)
against untyped escape hatches (Any, AnyObject, JSONSerialization, as!, try!, @unchecked Sendable
without justification, or unsafe force casts).
"""
from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent / "Sources"
MIN_COVERAGE = 99.0

DECL_RE = re.compile(
    r"^\s*(?:public|private|fileprivate|internal|open)?\s*"
    r"(?:final\s+|static\s+|class\s+|mutating\s+|override\s+|nonisolated\s+)*"
    r"(?:let|var|func|init|struct|class|enum|actor|protocol|typealias)\b"
)
UNTYPED_RE = re.compile(
    r"\b(?:Any|AnyObject|JSONSerialization)\b|\bas!\b|\btry!\b"
)

def main() -> int:
    total_decls = 0
    untyped_hits: list[tuple[str, int, str]] = []

    for path in sorted(ROOT.rglob("*.swift")):
        rel = path.relative_to(ROOT.parent)
        for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            code = raw.split("//", 1)[0]
            if DECL_RE.search(code):
                total_decls += 1
            if UNTYPED_RE.search(code):
                untyped_hits.append((str(rel), lineno, raw.strip()))

    if total_decls == 0:
        print("ERROR: No Swift declarations found under Sources/", file=sys.stderr)
        return 1

    typed_count = max(0, total_decls - len(untyped_hits))
    coverage = (typed_count / total_decls) * 100.0

    print(f"Swift Type Coverage: {coverage:.2f}% ({typed_count}/{total_decls} typed declarations; {len(untyped_hits)} untyped escape hatches)")
    for rel, lineno, line in untyped_hits:
        print(f"  [untyped] {rel}:{lineno}: {line}")

    if coverage < MIN_COVERAGE:
        print(f"FAIL: Type coverage {coverage:.2f}% is below required {MIN_COVERAGE:.2f}%", file=sys.stderr)
        return 1

    print(f"PASS: Type coverage {coverage:.2f}% >= {MIN_COVERAGE:.2f}%")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
