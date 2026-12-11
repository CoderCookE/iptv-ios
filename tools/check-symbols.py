#!/usr/bin/env python3
"""SF Symbol names, checked mechanically.

Run before every push:  python3 tools/check-symbols.py

Eric, Dec 11, 2026, past midnight: "also these are
annoying errors" - repeated `No symbol named
'person.2.swap' found in system symbol set`. It was not
a symbol at all; it read like one, which is the whole
trap. SwiftUI takes a String, nothing here compiles,
and the first checker was Eric's console.

This is an ALLOWLIST on purpose: the full SF Symbols
catalogue is not on this machine, and a guessed copy of
it would bless the next invention. Every name below was
swept Dec 11, 2026 - long-established symbols, or (the
switch-profile one) verified to exist in current SF
Symbols and fine at the 26.0 deployment targets. Adding
a symbol means verifying it exists (SF Symbols app, or
a rendered build with a clean console) and adding it
here in the same commit. If that feels like friction,
it is the point: an unverified name is exactly how
person.2.swap shipped.

Extraction: literals handed to systemImage:/systemName:
(ternaries across lines included), the return literals
of `var systemImage` switches, icon: literals, and the
poster placeholder default. A name built by string
interpolation would slip past; there are none today,
and keep it that way.
"""
import pathlib, re, sys

ALLOWED = {
    "airplayvideo",
    "antenna.radiowaves.left.and.right",
    "arrow.clockwise",
    "arrow.triangle.2.circlepath",
    "arrow.up.forward.app",
    "checkmark",
    "checkmark.circle",
    "checkmark.circle.fill",
    "chevron.down",
    "chevron.left",
    "chevron.right",
    "chevron.up",
    "circle",
    "clock.arrow.circlepath",
    "doc.on.doc",
    "exclamationmark.circle",
    "exclamationmark.triangle",
    "externaldrive",
    "eye",
    "eye.slash",
    "eye.slash.fill",
    "figure.2.and.child.holdinghands",
    "figure.child",
    "film",
    "film.stack",
    "folder.badge.plus",
    "gear",
    "gobackward.10",
    "goforward.10",
    "hourglass",
    "info.circle",
    "line.3.horizontal.decrease",
    "line.3.horizontal.decrease.circle",
    "list.bullet",
    "list.bullet.rectangle",
    "lock",
    "lock.fill",
    "lock.open",
    "magnifyingglass",
    "pause.circle",
    "pause.fill",
    "person",
    "person.2.arrow.trianglehead.counterclockwise",
    "person.crop.circle",
    "play.circle",
    "play.circle.fill",
    "play.fill",
    "play.rectangle",
    "plus",
    "star",
    "star.fill",
    "stethoscope",
    "stop.circle",
    "stop.fill",
    "trash",
    "tv",
    "tv.slash",
    "wrench.and.screwdriver",
}

root = pathlib.Path(__file__).resolve().parent.parent
LIT = re.compile(r'"([a-z][a-z0-9]*(?:\.[a-z0-9]+)*)"')
found = []  # (name, where)

for tree in ("iptv-ios", "iptv-tv"):
    for path in sorted((root / tree).rglob("*.swift")):
        text = path.read_text(errors="replace")
        lines = text.splitlines()
        def note(name, number, path=path):
            found.append((name, f"{path.relative_to(root)}:{number}"))
        for number, line in enumerate(lines, 1):
            code = line.split("//")[0]
            # A label argument: take this line and the next
            # two (a ternary's branches), stopping at a line
            # that plainly starts something else.
            if re.search(r"\b(systemImage|systemName|icon):", code):
                window = [code]
                for extra in lines[number:number + 2]:
                    extra = extra.split("//")[0]
                    if re.search(r"\b(Button|Text|Label|var |func |case )\b", extra) \
                            and "?" not in "".join(window) and ":" not in extra.split('"')[0]:
                        break
                    window.append(extra)
                    if extra.count(")") > extra.count("("):
                        break
                joined = "\n".join(window)
                after = joined[re.search(r"\b(?:systemImage|systemName|icon):", joined).end():]
                # Only the argument expression: up to the
                # closing paren that balances it, roughly -
                # literals before the first unmatched ')' or
                # a following labelled argument.
                after = re.split(r"\n\s*\w+:\s", after)[0]
                for name in LIT.findall(after):
                    note(name, number)
            if "placeholderSystemImage" in code and "=" in code:
                for name in LIT.findall(code.split("=", 1)[1]):
                    note(name, number)
        # `var systemImage: String { switch ... }` returns.
        for match in re.finditer(r"var systemImage: String \{(.*?)\n    \}", text, re.S):
            start = text[:match.start()].count("\n") + 1
            for name in LIT.findall(match.group(1)):
                note(name, start)

bad = [(n, w) for n, w in found if n not in ALLOWED]
if bad:
    for name, where in bad:
        print(f"{where}: symbol {name!r} is not on the verified allowlist "
              f"(tools/check-symbols.py) - verify it exists, then add it there")
    sys.exit(1)
print(f"check-symbols: clean ({len({n for n, _ in found})} symbols, {len(found)} uses)")
