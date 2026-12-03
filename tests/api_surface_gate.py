#!/usr/bin/env python3
"""Export-surface gate: diff the public API of two refs, full declarations.

    python3 tests/api_surface_gate.py 0.9.1 0.10.0
    python3 tests/api_surface_gate.py 0.9.1 HEAD --repo /path/to/qummy

Exit 1 on any removed export or structural signature change (params added,
removed, reordered, or retyped; return types; pragma/effect tags; const
values; object fields; enum members). A change that touches only a
default-value expression is non-breaking under the compatibility policy in
MIGRATING.md (every caller compiles unchanged): it is reported under
`default-changed` and the gate exits 0. Added symbols are reported, not
failed. Read-only: `git archive` into a temp directory, never checks out.

Unlike a name-only or first-line diff, every exported declaration is parsed
whole: routine headers span lines until the body `=` at paren depth 0, so a
changed default (`permissions = 0o660`), a tightened `{.raises.}`, or a
dropped `gcsafe` all count as signature changes. Object fields and enum
members compare as sets: an added field or member is an addition (reported,
not failed), a removed or retyped one fails the gate.

Modules are compared per file under src/, not via the facade's export lines:
`export common` re-exports a whole module, so the module diff is the only
view that sees every addition.
"""

from __future__ import annotations

import argparse
import pathlib
import re
import subprocess
import sys
import tempfile

ROUTINE = re.compile(
    r"^(proc|func|template|iterator|converter|method)\s+"
    r"([A-Za-z_][A-Za-z0-9_]*)\*(?![A-Za-z0-9_])"
)
SECTION = re.compile(r"^(type|const|var|let)\s*(?:#.*)?$")
INLINE_VALUE = re.compile(
    r"^(const|var|let)\s+([A-Za-z_][A-Za-z0-9_]*)\*(?=\s*[:=])"
)
MEMBER = re.compile(
    r"^(\s+)([A-Za-z_][A-Za-z0-9_]*)(\*)?\s*(:[^=]*)?=(?!=)"
)
OBJECT_FIELD = re.compile(
    r"^(\s+)([A-Za-z_][A-Za-z0-9_]*(?:\s*,\s*[A-Za-z_][A-Za-z0-9_]*)*)\*\s*:\s*(.+)$"
)
ENUM_MEMBER = re.compile(r"^\s+([A-Za-z_][A-Za-z0-9_]*)\*?(?:\s*=\s*\S+)?\s*(?:#.*)?$")
IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")

CONTINUATION_CHARS = "(,:{[="


def strip_comments(text: str) -> str:
    """Remove `#` comments outside string and char literals."""
    out: list[str] = []
    in_string = in_char = False
    i = 0
    while i < len(text):
        ch = text[i]
        if in_string:
            if ch == "\\":
                out.append(text[i:i + 2])
                i += 2
                continue
            if ch == '"':
                in_string = False
        elif in_char:
            if ch == "\\":
                out.append(text[i:i + 2])
                i += 2
                continue
            if ch == "'":
                in_char = False
        elif ch == '"':
            in_string = True
        elif ch == "'":
            in_char = True
        elif ch == "#":
            while i < len(text) and text[i] != "\n":
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def normalize(decl: str) -> str:
    """Style-insensitive form: collapse whitespace, fold identifier case.

    Nim identifiers ignore case (past the first letter) and underscores, so
    `openarray` and `openArray` are the same type; normalizing both avoids
    false positives without hiding a real rename.
    """
    decl = re.sub(r"\s+", " ", strip_comments(decl)).strip()
    if decl.endswith("="):
        decl = decl[:-1].rstrip()

    def fold(match: re.Match[str]) -> str:
        token = match.group(0).replace("_", "")
        return token[:1] + token[1:].lower() if token else token

    parts: list[str] = []
    for piece in re.split(r'("[^"\n]*"|\'(?:\\.|[^\'])\')', decl):
        if piece.startswith(('"', "'")):
            parts.append(piece)
        else:
            parts.append(IDENT.sub(fold, piece))
    return "".join(parts)


def scan_routine_header(text: str, start: int) -> str:
    """Consume a routine header up to the body `=` or end of statement."""
    depth = 0
    i = start
    while i < len(text):
        ch = text[i]
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif ch == '"':
            i += 1
            while i < len(text) and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
        elif ch == "'":
            i += 1
            while i < len(text) and text[i] != "'":
                i += 2 if text[i] == "\\" else 1
        elif depth == 0 and ch == "=" and text[i + 1:i + 2] != "=":
            prev = text[i - 1:i]
            if prev not in "<>!=":
                break
        elif depth == 0 and ch == "\n":
            rest = text[start:i].rstrip()
            nxt = text[i + 1:].lstrip(" \t")
            if not rest.endswith(tuple(CONTINUATION_CHARS)) and not nxt.startswith((".", "{")):
                break
        i += 1
    return text[start:i]


class TypeEntry:
    def __init__(self, kind: str, sig: str, members: dict[str, str] | None):
        self.kind = kind
        self.sig = sig
        self.members = members  # object: field -> type; enum: member -> ""; else None


class Surface:
    def __init__(self) -> None:
        self.routines: dict[str, set[str]] = {}
        self.values: dict[str, str] = {}
        self.types: dict[str, TypeEntry] = {}

    def total(self) -> int:
        return len(self.routines) + len(self.values) + len(self.types)


def parse_object_members(lines: list[str], start: int, base_indent: int) -> dict[str, str]:
    fields: dict[str, str] = {}
    for line in lines[start:]:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip())
        if indent <= base_indent:
            break
        match = OBJECT_FIELD.match(line)
        if match:
            field_type = normalize(match.group(3))
            for name in re.split(r"\s*,\s*", match.group(2)):
                fields[name] = field_type
    return fields


def parse_enum_members(lines: list[str], start: int, base_indent: int) -> dict[str, str]:
    members: dict[str, str] = {}
    for line in lines[start:]:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip())
        if indent <= base_indent:
            break
        match = ENUM_MEMBER.match(line)
        if match:
            members[match.group(1)] = ""
    return members


def parse_module(text: str) -> Surface:
    surface = Surface()
    lines = text.splitlines()
    offset = 0  # char offset of lines[0] in text
    i = 0
    while i < len(lines):
        line = lines[i]
        routine = ROUTINE.match(line)
        if routine:
            header = scan_routine_header(text, offset + routine.start())
            surface.routines.setdefault(routine.group(2), set()).add(normalize(header))
        else:
            inline = INLINE_VALUE.match(line)
            if inline:
                body = [line]
                j = i + 1
                while j < len(lines) and (not lines[j].strip() or lines[j][0] in " \t"):
                    body.append(lines[j])
                    j += 1
                surface.values[inline.group(2)] = normalize("\n".join(body))
                i = j
                offset = sum(len(ln) + 1 for ln in lines[:i])
                continue
            if SECTION.match(line):
                section = line.strip()
                j = i + 1
                while j < len(lines):
                    member_line = lines[j]
                    if not member_line.strip():
                        j += 1
                        continue
                    if member_line[0] not in " \t":
                        break
                    member = MEMBER.match(member_line)
                    if member is None:
                        j += 1
                        continue
                    name = member.group(2)
                    exported = member.group(3) == "*"
                    member_indent = len(member.group(1))
                    # Member body: lines until the next member-shaped line at
                    # the same indent or a dedent out of the section. Comment
                    # lines are skipped so a doc edit is not a signature diff.
                    k = j + 1
                    body = [member_line]
                    while k < len(lines):
                        nxt = lines[k]
                        if not nxt.strip():
                            k += 1
                            continue
                        indent = len(nxt) - len(nxt.lstrip())
                        if indent == 0:
                            break
                        if indent <= member_indent and MEMBER.match(nxt):
                            break
                        if not nxt.lstrip().startswith("#"):
                            body.append(nxt)
                        k += 1
                    if exported:
                        if section == "type":
                            surface.types[name] = make_type_entry(
                                normalize(member_line), normalize("\n".join(body)),
                                lines, j, member_indent,
                            )
                        else:
                            surface.values[name] = normalize("\n".join(body))
                    j = k
                    continue
                i = j
                offset = sum(len(ln) + 1 for ln in lines[:i])
                continue
        i += 1
        offset += len(line) + 1
    return surface


def make_type_entry(
    member_line: str, full: str, lines: list[str], start: int, base_indent: int
) -> TypeEntry:
    rhs = member_line.split("=", 1)[1].strip() if "=" in member_line else ""
    if rhs.startswith("object") or rhs.startswith("ref object"):
        head = normalize(member_line)
        return TypeEntry("object", head, parse_object_members(lines, start + 1, base_indent))
    if rhs.startswith("enum"):
        return TypeEntry("enum", normalize(member_line), parse_enum_members(lines, start + 1, base_indent))
    return TypeEntry("alias", full, None)


def extract(repo: str, ref: str, dest: pathlib.Path) -> dict[str, Surface]:
    archive = subprocess.run(
        ["git", "-C", repo, "archive", ref, "src"], check=True, capture_output=True
    ).stdout
    subprocess.run(["tar", "-x", "-C", str(dest)], input=archive, check=True)
    modules: dict[str, Surface] = {}
    for path in sorted(dest.rglob("*.nim")):
        rel = str(path.relative_to(dest))
        modules[rel] = parse_module(path.read_text(errors="ignore"))
    return modules


def strip_defaults(sig: str) -> str:
    """Drop default-value expressions from a normalized signature.

    A default-value change is non-breaking under the compatibility policy
    (every caller compiles unchanged), so two signatures equal after this
    strip differ only in defaults. Depth-aware: a default expression may
    itself contain commas and parens (`max(countProcessors(), 1)`).
    """
    out: list[str] = []
    depth = 0
    i = 0
    while i < len(sig):
        ch = sig[i]
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif (
            ch == "="
            and depth >= 1
            and sig[i + 1:i + 2] != "="
            and sig[i - 1:i] not in "<>!="
        ):
            inner = depth
            i += 1
            while i < len(sig):
                nxt = sig[i]
                if nxt in "([{":
                    inner += 1
                elif nxt in ")]}":
                    if inner == depth:
                        break
                    inner -= 1
                elif nxt == "," and inner == depth:
                    break
                i += 1
            continue
        out.append(ch)
        i += 1
    return re.sub(r"\s+([,)])", r"\1", re.sub(r"\s+", " ", "".join(out))).strip()


def diff_module(
    name: str, old: Surface, new: Surface
) -> tuple[list[str], list[str], list[str]]:
    """Return (failures, additions, default_changes) message lines."""
    failures: list[str] = []
    additions: list[str] = []
    default_changes: list[str] = []

    for sym in sorted(set(old.routines) - set(new.routines)):
        failures.append(f"{name}: removed routine {sym}")
    for sym in sorted(set(new.routines) - set(old.routines)):
        additions.append(f"{name}: added routine {sym}")
    for sym in sorted(set(old.routines) & set(new.routines)):
        gone = sorted(old.routines[sym] - new.routines[sym])
        arrived = sorted(new.routines[sym] - old.routines[sym])
        # Pair signatures that differ only in default values: same skeleton
        # after stripping defaults means every caller still compiles.
        skeletons: dict[str, list[str]] = {}
        for sig in arrived:
            skeletons.setdefault(strip_defaults(sig), []).append(sig)
        for sig in gone:
            match = skeletons.get(strip_defaults(sig))
            if match:
                new_sig = match.pop(0)
                default_changes.append(
                    f"{name}: default changed {sym}"
                    f"\n    OLD {sig}\n    NEW {new_sig}"
                )
            else:
                failures.append(f"{name}: signature changed {sym}\n    OLD {sig}")
        for sigs in skeletons.values():
            for sig in sigs:
                additions.append(f"{name}: added overload {sym}: {sig[:120]}")

    for sym in sorted(set(old.values) - set(new.values)):
        failures.append(f"{name}: removed {sym}")
    for sym in sorted(set(new.values) - set(old.values)):
        additions.append(f"{name}: added {sym}")
    for sym in sorted(set(old.values) & set(new.values)):
        if old.values[sym] != new.values[sym]:
            if sym.replace("_", "").lower() == "qummyversion":
                # Release-mechanical: the version constant changes every
                # release by design; release.yml separately refuses a tag
                # whose qummyVersion does not match it.
                additions.append(
                    f"{name}: version constant bumped {sym} "
                    f"({old.values[sym]} -> {new.values[sym]})"
                )
                continue
            failures.append(
                f"{name}: value changed {sym}\n    OLD {old.values[sym][:160]}"
                f"\n    NEW {new.values[sym][:160]}"
            )

    for sym in sorted(set(old.types) - set(new.types)):
        failures.append(f"{name}: removed type {sym}")
    for sym in sorted(set(new.types) - set(old.types)):
        additions.append(f"{name}: added type {sym}")
    for sym in sorted(set(old.types) & set(new.types)):
        o, n = old.types[sym], new.types[sym]
        if o.kind != n.kind or o.sig != n.sig:
            failures.append(
                f"{name}: type changed {sym}\n    OLD {o.sig[:160]}\n    NEW {n.sig[:160]}"
            )
            continue
        if o.members is None or n.members is None:
            continue
        for field in sorted(set(o.members) - set(n.members)):
            failures.append(f"{name}: removed {sym}.{field}")
        for field in sorted(set(n.members) - set(o.members)):
            additions.append(f"{name}: added {sym}.{field}")
        for field in sorted(set(o.members) & set(n.members)):
            if o.members[field] != n.members[field]:
                failures.append(
                    f"{name}: field retyped {sym}.{field}"
                    f"\n    OLD {o.members[field][:120]}\n    NEW {n.members[field][:120]}"
                )
    return failures, additions, default_changes


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("old", help="baseline ref (tag, branch, or SHA)")
    parser.add_argument("new", help="candidate ref")
    parser.add_argument("--repo", default=str(pathlib.Path(__file__).resolve().parent.parent))
    args = parser.parse_args()

    with tempfile.TemporaryDirectory() as tmp:
        old_dir = pathlib.Path(tmp, "old")
        new_dir = pathlib.Path(tmp, "new")
        old_dir.mkdir()
        new_dir.mkdir()
        old = extract(args.repo, args.old, old_dir)
        new = extract(args.repo, args.new, new_dir)

    failures: list[str] = []
    additions: list[str] = []
    default_changes: list[str] = []
    for module in sorted(set(old) | set(new)):
        if module not in new:
            failures.append(f"{module}: module removed")
        elif module not in old:
            surface = new[module]
            additions.append(
                f"{module}: added module ({surface.total()} exported symbols)"
            )
        else:
            f, a, d = diff_module(module, old[module], new[module])
            failures.extend(f)
            additions.extend(a)
            default_changes.extend(d)

    old_total = sum(s.total() for s in old.values())
    new_total = sum(s.total() for s in new.values())
    print(f"{args.old}: {old_total} exported symbols in {len(old)} modules")
    print(f"{args.new}: {new_total} exported symbols in {len(new)} modules")
    print(f"added ({len(additions)}):")
    for line in additions:
        print(f"  {line}")
    print(f"default-changed ({len(default_changes)}):")
    for line in default_changes:
        print(f"  {line}")
    if failures:
        print(f"breaking ({len(failures)}):", file=sys.stderr)
        for line in failures:
            print(f"  {line}", file=sys.stderr)
        return 1
    print("breaking (0): OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
