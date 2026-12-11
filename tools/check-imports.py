#!/usr/bin/env python3
"""Explicit-import traps, checked mechanically.

Run before every push:  python3 tools/check-imports.py

This project does not get Combine (or SwiftData, or
SwiftUI) for free through Foundation, and "remember the
import" has now failed three times in two days -
PlaybackCenter, SeriesGroupingV2 (92f7e0e0), and
LaunchSafetyV2 on Dec 10, 2026, each found by Eric's
build instead of by us. Memory is not a mechanism;
this script is.

Rules are deliberately low-false-positive: a file that
uses the marker in code (comments and string literals
are stripped first) must import the module. Exit 1
with file:line for every violation.
"""
import pathlib, re, sys

RULES = [
    # (module, marker regex, why)
    ("Combine", r"@Published\b|ObservableObject\b|AnyCancellable\b|\.sink\s*\{|PassthroughSubject\b|CurrentValueSubject\b",
     "@Published/ObservableObject need Combine explicitly"),
    ("SwiftData", r"@Model\b|ModelContainer\b|ModelContext\b|FetchDescriptor\b|#Predicate\b|@Query\b|PersistentModel\b",
     "SwiftData types need SwiftData"),
    ("SwiftUI", r":\s*View\b|@State\b|@StateObject\b|@ObservedObject\b|@Environment\b|@AppStorage\b|ViewBuilder\b",
     "SwiftUI views/property wrappers need SwiftUI"),
]

root = pathlib.Path(__file__).resolve().parent.parent
trees = [root / d for d in ("iptv-ios", "iptv-tv", "iptv-iosTests")]
violations = []

def strip(source: str) -> str:
    # Blank comments and strings, keeping line numbers.
    source = re.sub(r"//[^\n]*", "", source)
    source = re.sub(r'"(?:\\.|[^"\\\n])*"', '""', source)
    return source

for tree in trees:
    for path in sorted(tree.rglob("*.swift")):
        text = path.read_text(errors="replace")
        code = strip(text)
        imports = set(re.findall(r"^\s*import\s+(\w+)", text, re.M))
        # @testable import of the app module re-exports
        # nothing reliably; tests follow the same rules.
        for module, marker, why in RULES:
            if module in imports:
                continue
            for number, line in enumerate(code.splitlines(), 1):
                if re.search(marker, line):
                    violations.append(
                        f"{path.relative_to(root)}:{number}: "
                        f"missing `import {module}` ({why}): {line.strip()[:90]}")
                    break

if violations:
    print("\n".join(violations))
    print(f"\n{len(violations)} missing import(s). Fix before pushing.")
    sys.exit(1)
print("check-imports: clean")
