#!/usr/bin/env python3
"""Export-surface gate: diff the public API of two refs, full declarations.

    python3 tests/api_surface_gate.py 0.9.1 0.10.0
    python3 tests/api_surface_gate.py 0.9.1 HEAD --repo /path/to/qummy

Exit 1 on any removed export or structural signature change (params added,
removed, reordered, or retyped; return types; pragma/effect tags; const
values; object fields; enum members). A change that touches only a
default-value expression is non-breaking under the compatibility policy in
MIGRATING.md (every caller compiles unchanged): it is reported under
`default-changed` and the gate exits 0. Adding or changing only the
`{.deprecated.}` pragma is likewise reported under `deprecated`, not failed:
the policy announces deprecation one minor release before removal. Removal
itself stays breaking even for a deprecated symbol; the failure message says
to confirm the deprecation window. Added symbols are reported, not failed.
Read-only: `git archive` into a temp directory, never checks out.

Fail-closed: any line that carries an export marker (`name*` followed by
`:`/`=`/`{`/`[` or a routine keyword) whose symbol the parser did not record
is reported as an unparsed export shape and fails the gate, so a future
declaration shape the parser does not know cannot enter the surface
silently.

    python3 tests/api_surface_gate.py --self-test   # parser fixture checks

Unlike a name-only or first-line diff, every exported declaration is parsed
whole: routine headers span lines until the body `=` at paren depth 0, so a
changed default (`permissions = 0o660`), a tightened `{.raises.}`, or a
dropped `gcsafe` all count as signature changes. Object fields and enum
members compare as sets: an added field or member is an addition (reported,
not failed), a removed or retyped one fails the gate; a field that only
gains or changes its default (`a*: int = 2`) is reported as `default-changed`.

Modules are compared per file under src/, not via the facade's export lines:
`export common` re-exports a whole module, so the module diff is the only
view that sees every addition.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import subprocess
import sys
import tempfile

ROUTINE = re.compile(
    # Leading whitespace allowed: exported routines also appear indented
    # inside `when defined(...)` blocks and template bodies; Nim rejects the
    # export marker on truly nested procs, so an indented `proc name*(` is
    # always surface-relevant.
    r"^\s*(proc|func|template|iterator|converter|method|macro)\s+"
    r"([A-Za-z_][A-Za-z0-9_]*)\*(?![A-Za-z0-9_])"
)
SECTION = re.compile(r"^(\s*)(type|const|var|let)\s*(?:#.*)?$")
INLINE_VALUE = re.compile(
    r"^(const|var|let)\s+([A-Za-z_][A-Za-z0-9_]*)\*(?=\s*[:=])"
)
MEMBER = re.compile(
    r"^(\s+)([A-Za-z_][A-Za-z0-9_]*)(\*)?(\[[^\]]*\])?\s*"
    r"(\{\.[^}]*\})?\s*(:[^=]*)?=(?!=)"
)
OBJECT_FIELD = re.compile(
    r"^(\s+)([A-Za-z_][A-Za-z0-9_]*\*?(?:\s*,\s*[A-Za-z_][A-Za-z0-9_]*\*?)*)\*\s*:\s*(.+)$"
)
ENUM_MEMBER = re.compile(r"^\s+([A-Za-z_][A-Za-z0-9_]*)\*?(?:\s*=\s*\S+)?\s*(?:#.*)?$")
IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")

# Fail-closed net for export shapes the parser does not know. A declaration
# position is a line whose first token is a routine keyword followed by
# `name*`, or `name*` immediately followed by `:`/`=`/`{`/`[` (the `(` case
# belongs to routines, so a parenthesised multiplication like `x*(y)` cannot
# match here).
EXPORT_SHAPE = re.compile(
    r"^\s*(?:(?:proc|func|method|iterator|converter|template|macro)\s+"
    r"([A-Za-z_][A-Za-z0-9_]*)\*|"
    r"(?:(?:const|var|let)\s+)?([A-Za-z_][A-Za-z0-9_]*)\*\s*[:={\[])"
)

PRAGMA_BLOCK = re.compile(r"\{\.\s*(.*?)\s*\.\}")
IMPORT_LINE = re.compile(r"^\s*import\s+(.+)$")
FROM_IMPORT_LINE = re.compile(r"^\s*from\s+([^\s]+)\s+import\b")
EXPORT_LINE = re.compile(r"^\s*export\s+(.+)$")

CONTINUATION_CHARS = "(,:{[="


def _is_ident_char(ch: str) -> bool:
    return ch.isalnum() or ch == "_"


def _skip_string(text: str, i: int) -> int:
    """Return the index after the closing quote for the string at text[i]."""
    n = len(text)
    if text.startswith('"""', i):
        j = i + 3
        while j < n:
            if text.startswith('"""', j):
                while j < n and text[j] == '"':
                    j += 1
                return j
            j += 1
        return n
    if i > 0 and text[i - 1] in ("r", "R") and (i == 1 or not _is_ident_char(text[i - 2])):
        j = i + 1
        while j < n:
            if text[j] == '"':
                if j + 1 < n and text[j + 1] == '"':
                    j += 2
                    continue
                return j + 1
            j += 1
        return n
    j = i + 1
    while j < n:
        if text[j] == "\\" and j + 1 < n:
            j += 2
            continue
        if text[j] == '"':
            return j + 1
        j += 1
    return n


def _try_skip_char(text: str, i: int) -> int | None:
    """Return the index after a Nim char literal at text[i], or None."""
    if i > 0 and _is_ident_char(text[i - 1]):
        # Numeric type suffix such as 0'i64 or 0xff'u8, not a char literal.
        return None
    n = len(text)
    if i + 2 >= n:
        return None
    if text[i + 1] == "\\":
        j = i + 3
        while j < n and text[j] != "'":
            if text[j] in ("\r", "\n"):
                return None
            j += 1
        return j + 1 if j < n else None
    if text[i + 1] not in ("'", "\r", "\n") and text[i + 2] == "'":
        return i + 3
    return None


def _skip_block_comment(text: str, i: int) -> int | None:
    """Return the index after a Nim block comment at text[i], or None."""
    if text.startswith("##[", i):
        j = i + 3
    elif text.startswith("#[", i):
        j = i + 2
    else:
        return None
    n = len(text)
    depth = 1
    while j < n and depth > 0:
        if text.startswith("##[", j):
            depth += 1
            j += 3
        elif text.startswith("#[", j):
            depth += 1
            j += 2
        elif text.startswith("]##", j):
            depth -= 1
            j += 3
        elif text.startswith("]#", j):
            depth -= 1
            j += 2
        else:
            j += 1
    return j


def strip_comments(text: str) -> str:
    """Remove `#` and `#[ ... ]#` comments outside string and char literals."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == '"':
            end = _skip_string(text, i)
            out.append(text[i:end])
            i = end
            continue
        if ch == "'":
            end = _try_skip_char(text, i)
            if end is not None:
                out.append(text[i:end])
                i = end
                continue
        if ch == "#":
            end = _skip_block_comment(text, i)
            if end is not None:
                newlines = text[i:end].count("\n")
                out.append("\n" * newlines if newlines else " ")
                i = end
                continue
            while i < n and text[i] != "\n":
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
    for piece in re.split(r'("(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])\')', decl):
        if piece.startswith(('"', "'")):
            parts.append(piece)
        else:
            parts.append(IDENT.sub(fold, piece))
    return "".join(parts)


def strip_deprecated(sig: str) -> str:
    """Drop the `deprecated` tag from pragma blocks in a normalized signature.

    Two signatures equal after this strip differ only by the presence or
    wording of `{.deprecated.}`: the policy announces deprecation one minor
    before removal, so that delta is reported, not failed.
    """

    def clean(match: re.Match[str]) -> str:
        tags = [t.strip() for t in match.group(1).split(",")]
        tags = [
            t for t in tags if t and t != "deprecated" and not t.startswith("deprecated:")
        ]
        if not tags:
            return ""
        return "{." + ", ".join(tags) + ".}"

    return re.sub(r"\s+", " ", PRAGMA_BLOCK.sub(clean, sig)).strip()


def scan_routine_header(text: str, start: int) -> str:
    """Consume a routine header up to the body `=` or end of statement."""
    depth = 0
    i = start
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == '"':
            i = _skip_string(text, i)
            continue
        if ch == "'":
            end = _try_skip_char(text, i)
            if end is not None:
                i = end
                continue
        elif ch == "#":
            end = _skip_block_comment(text, i)
            if end is not None:
                i = end
                continue
            while i < n and text[i] != "\n":
                i += 1
            continue
        elif ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif depth == 0 and ch == "=" and text[i + 1:i + 2] != "=":
            prev = text[i - 1:i]
            if prev not in "<>!=":
                break
        elif depth == 0 and ch == "\n":
            rest = strip_comments(text[start:i]).rstrip()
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
        # Local module stems imported and re-export entries (`(mod_stem|None, sym)`).
        self.imports: set[str] = set()
        self.exports: list[tuple[str | None, str]] = []
        # Export-marked names the parser could not classify (fail-closed).
        self.unknown: list[str] = []

    def total(self) -> int:
        return len(self.routines) + len(self.values) + len(self.types)

    def known_names(self) -> set[str]:
        names = set(self.routines) | set(self.values) | set(self.types)
        for entry in self.types.values():
            if entry.members:
                names |= set(entry.members)
        return names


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
                # Comma-grouped declarations carry one `*` per name
                # (`maxHeadersLen*, maxBodyLen*: int`); strip it here.
                name = name.rstrip("*")
                if name:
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
    raw_lines = text.splitlines(keepends=True)
    lines = text.splitlines()
    offsets: list[int] = []
    pos = 0
    for raw in raw_lines:
        offsets.append(pos)
        pos += len(raw)
    i = 0
    while i < len(lines):
        line = lines[i]
        routine = ROUTINE.match(line)
        if routine:
            header = scan_routine_header(text, offsets[i] + routine.start())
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
                continue
            section_match = SECTION.match(line)
            if section_match:
                # Sections may be indented (inside `when defined(...)`
                # blocks); members are lines indented deeper than the
                # keyword, and the section ends at the first line back at
                # the keyword's indent or shallower.
                section = section_match.group(2)
                section_indent = len(section_match.group(1))
                j = i + 1
                while j < len(lines):
                    member_line = lines[j]
                    if not member_line.strip():
                        j += 1
                        continue
                    if len(member_line) - len(member_line.lstrip()) <= section_indent:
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
                        if indent <= section_indent:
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
                continue
        i += 1
    # Parse local import stems and `export` re-export statements (including
    # multi-line comma/bracket continuations) so moved+re-exported symbols can
    # be verified against their new home module.
    clean_lines = strip_comments(text).splitlines()
    stmt_buf: str | None = None
    stmts: list[str] = []
    for raw_ln in clean_lines:
        s = raw_ln.strip()
        if stmt_buf is not None:
            if not s:
                stmts.append(stmt_buf)
                stmt_buf = None
                continue
            stmt_buf += " " + s
            if not s.endswith((",", "[")):
                stmts.append(stmt_buf)
                stmt_buf = None
        elif re.match(r"^(?:import|from|export)\b", s):
            if s.endswith((",", "[")):
                stmt_buf = s
            else:
                stmts.append(s)
    if stmt_buf is not None:
        stmts.append(stmt_buf)

    for st in stmts:
        m_from = FROM_IMPORT_LINE.match(st)
        if m_from:
            stem = m_from.group(1).strip().strip('"').split("/")[-1].split(".")[0]
            if stem:
                surface.imports.add(stem)
            continue
        m_imp = IMPORT_LINE.match(st)
        if m_imp:
            body = re.sub(r"\{\.[^}]*\.\}", "", m_imp.group(1))
            # Expand `prefix/[a, b]` groups into individual module entries.
            body = re.sub(
                r"[^\s,\[]+\[([^\]]*)\]",
                lambda g: ",".join(x.strip() for x in g.group(1).split(",")),
                body,
            )
            for item in body.split(","):
                tok = item.strip().split(" as ")[0].strip().strip('"')
                if not tok:
                    continue
                stem = tok.split("/")[-1].split(".")[0]
                if stem:
                    surface.imports.add(stem)
            continue
        m_exp = EXPORT_LINE.match(st)
        if m_exp:
            for item in m_exp.group(1).split(","):
                tok = item.strip()
                if not tok:
                    continue
                if "." in tok:
                    mod_part, sym_part = tok.rsplit(".", 1)
                    mod_stem = mod_part.strip().split("/")[-1]
                    sym_name = sym_part.strip().strip("`")
                    if mod_stem and sym_name:
                        surface.exports.append((mod_stem, sym_name))
                else:
                    surface.exports.append((None, tok.strip("`")))

    # Fail closed on export shapes the parser did not classify: an export
    # marker whose name is nowhere in the recorded surface means a
    # declaration form this parser does not know (e.g. a const guarded by a
    # `when` block), and it must not enter the surface silently.
    known = surface.known_names()
    for line in clean_lines:
        match = EXPORT_SHAPE.match(line)
        if match:
            name = match.group(1) or match.group(2)
            if name not in known:
                surface.unknown.append(name)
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
        if ch == '"':
            end = _skip_string(sig, i)
            out.append(sig[i:end])
            i = end
            continue
        if ch == "'":
            end = _try_skip_char(sig, i)
            if end is not None:
                out.append(sig[i:end])
                i = end
                continue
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
                if nxt == '"':
                    i = _skip_string(sig, i)
                    continue
                if nxt == "'":
                    end = _try_skip_char(sig, i)
                    if end is not None:
                        i = end
                        continue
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


# Decision D3 (0.14.0): the public API is the facade plus these modules.
# Modules under src/qummy/private/ are internal and not scanned; any other
# candidate module outside this list fails the gate until it is listed here
# or moved under private/. Baseline modules outside private/ stay scanned,
# so a module that leaves the public set reports as removed.
PUBLIC_MODULES = frozenset(
    ["src/qummy.nim"]
    + [f"src/qummy/{m}.nim" for m in (
        "cookies", "fileloggers", "health", "helpers", "metrics", "middlewares",
        "multipart", "ratelimit", "routers", "static_files", "trusted_proxy",
    )]
)
PRIVATE_PREFIX = "src/qummy/private/"

VERSION_MODULE = "src/qummy/metrics.nim"
VERSION_VALUE = re.compile(r'const qummyversion\* = "[^"\n]*"')

DEPRECATION_NOTE = (
    " (deprecated at the baseline; MIGRATING.md requires one minor release "
    "of deprecation notice before removal: confirm that window has passed "
    "and record the removal in the changelog)"
)


def resolve_reexported(
    module_name: str,
    sym: str,
    kind: str,
    new_modules: dict[str, Surface] | None,
) -> str | None:
    """If `new_modules[module_name]` re-exports `sym` (of `kind`: routines/values/types)
    from another local module in `new_modules`, return that target module path."""
    if not new_modules or module_name not in new_modules:
        return None
    surface = new_modules[module_name]
    stem_to_mod: dict[str, str] = {}
    for mod_path in new_modules:
        stem = pathlib.Path(mod_path).stem
        stem_to_mod[stem] = mod_path

    def has_sym(mod_path: str) -> bool:
        target = new_modules[mod_path]
        return sym in getattr(target, kind)

    for exp_mod, exp_sym in surface.exports:
        if exp_mod is not None:
            if exp_sym == sym and exp_mod in stem_to_mod:
                target_path = stem_to_mod[exp_mod]
                if target_path != module_name and has_sym(target_path):
                    return target_path
        else:
            if exp_sym in stem_to_mod and exp_sym in surface.imports:
                target_path = stem_to_mod[exp_sym]
                if target_path != module_name and has_sym(target_path):
                    return target_path
            if exp_sym == sym:
                for imp in sorted(surface.imports):
                    target_path = stem_to_mod.get(imp)
                    if target_path and target_path != module_name and has_sym(target_path):
                        return target_path
    return None


def _has_deprecated_pragma(sig: str) -> bool:
    for match in PRAGMA_BLOCK.finditer(sig):
        for tag in (t.strip() for t in match.group(1).split(",")):
            if tag == "deprecated" or tag.startswith("deprecated:"):
                return True
    return False


def _deprecation_kind(old_sig: str, new_sig: str) -> str:
    old_dep = _has_deprecated_pragma(old_sig)
    new_dep = _has_deprecated_pragma(new_sig)
    if new_dep and not old_dep:
        return "deprecation announced"
    if old_dep and not new_dep:
        return "deprecation lifted"
    return "deprecation changed"


def _diff_routine_sym(
    name: str,
    sym: str,
    old_sigs: set[str],
    new_sigs: set[str],
    failures: list[str],
    additions: list[str],
    default_changes: list[str],
    deprecations: list[str],
) -> None:
    gone = sorted(old_sigs - new_sigs)
    arrived = sorted(new_sigs - old_sigs)
    dep_pool: dict[str, list[str]] = {}
    for sig in arrived:
        dep_pool.setdefault(strip_deprecated(sig), []).append(sig)
    remaining_gone: list[str] = []
    for sig in gone:
        match = dep_pool.get(strip_deprecated(sig))
        if match:
            new_sig = match.pop(0)
            kind = _deprecation_kind(sig, new_sig)
            deprecations.append(
                f"{name}: {kind} {sym}"
                f"\n    OLD {sig}\n    NEW {new_sig}"
            )
        else:
            remaining_gone.append(sig)
    arrived = [sig for sigs in dep_pool.values() for sig in sigs]
    gone = remaining_gone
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
            note = DEPRECATION_NOTE if "deprecated" in sig else ""
            failures.append(f"{name}: signature changed {sym}{note}\n    OLD {sig}")
    for sigs in skeletons.values():
        for sig in sigs:
            additions.append(f"{name}: added overload {sym}: {sig[:120]}")


def _diff_type_sym(
    name: str,
    sym: str,
    o: TypeEntry,
    n: TypeEntry,
    failures: list[str],
    additions: list[str],
    default_changes: list[str],
    deprecations: list[str],
) -> None:
    if o.kind != n.kind:
        failures.append(
            f"{name}: type changed {sym}\n    OLD {o.sig[:160]}\n    NEW {n.sig[:160]}"
        )
        return
    if o.sig != n.sig:
        if strip_deprecated(o.sig) == strip_deprecated(n.sig):
            deprecations.append(
                f"{name}: {_deprecation_kind(o.sig, n.sig)} {sym}"
                f"\n    OLD {o.sig[:160]}\n    NEW {n.sig[:160]}"
            )
        else:
            failures.append(
                f"{name}: type changed {sym}\n    OLD {o.sig[:160]}\n    NEW {n.sig[:160]}"
            )
            return
    if o.members is None or n.members is None:
        return
    for field in sorted(set(o.members) - set(n.members)):
        failures.append(f"{name}: removed {sym}.{field}")
    for field in sorted(set(n.members) - set(o.members)):
        additions.append(f"{name}: added {sym}.{field}")
    for field in sorted(set(o.members) & set(n.members)):
        old_t, new_t = o.members[field], n.members[field]
        if old_t == new_t:
            continue
        # A field default (`a*: int = 2`) is a default-value change, not a
        # retype: wrapping in parens lets strip_defaults drop the `= ...`.
        if strip_defaults(f"({old_t})") == strip_defaults(f"({new_t})"):
            default_changes.append(
                f"{name}: default changed {sym}.{field}"
                f"\n    OLD {old_t[:120]}\n    NEW {new_t[:120]}"
            )
        else:
            failures.append(
                f"{name}: field retyped {sym}.{field}"
                f"\n    OLD {o.members[field][:120]}\n    NEW {n.members[field][:120]}"
            )


def diff_module(
    name: str,
    old: Surface,
    new: Surface,
    new_modules: dict[str, Surface] | None = None,
    relocated: list[str] | None = None,
) -> tuple[list[str], list[str], list[str], list[str]]:
    """Return (failures, additions, default_changes, deprecations) lines."""
    failures: list[str] = []
    additions: list[str] = []
    default_changes: list[str] = []
    deprecations: list[str] = []

    for sym in sorted(set(old.routines) - set(new.routines)):
        target = resolve_reexported(name, sym, "routines", new_modules)
        if target is not None and new_modules is not None:
            before = len(failures)
            _diff_routine_sym(
                name, sym, old.routines[sym], new_modules[target].routines[sym],
                failures, additions, default_changes, deprecations,
            )
            if len(failures) == before and relocated is not None:
                relocated.append(f"{name}: relocated routine {sym} -> {target} (re-exported)")
        else:
            note = DEPRECATION_NOTE if any("deprecated" in s for s in old.routines[sym]) else ""
            failures.append(f"{name}: removed routine {sym}{note}")
    for sym in sorted(set(new.routines) - set(old.routines)):
        additions.append(f"{name}: added routine {sym}")
    for sym in sorted(set(old.routines) & set(new.routines)):
        _diff_routine_sym(
            name, sym, old.routines[sym], new.routines[sym],
            failures, additions, default_changes, deprecations,
        )

    for sym in sorted(set(old.values) - set(new.values)):
        target = resolve_reexported(name, sym, "values", new_modules)
        if target is not None and new_modules is not None:
            old_val = old.values[sym]
            new_val = new_modules[target].values[sym]
            if old_val == new_val:
                if relocated is not None:
                    relocated.append(f"{name}: relocated {sym} -> {target} (re-exported)")
            elif strip_deprecated(old_val) == strip_deprecated(new_val):
                deprecations.append(
                    f"{name}: {_deprecation_kind(old_val, new_val)} {sym}"
                    f"\n    OLD {old_val[:160]}\n    NEW {new_val[:160]}"
                )
                if relocated is not None:
                    relocated.append(f"{name}: relocated {sym} -> {target} (re-exported)")
            else:
                failures.append(
                    f"{name}: value changed {sym}\n    OLD {old_val[:160]}"
                    f"\n    NEW {new_val[:160]}"
                )
        else:
            note = DEPRECATION_NOTE if "deprecated" in old.values[sym] else ""
            failures.append(f"{name}: removed {sym}{note}")
    for sym in sorted(set(new.values) - set(old.values)):
        additions.append(f"{name}: added {sym}")
    for sym in sorted(set(old.values) & set(new.values)):
        if old.values[sym] != new.values[sym]:
            if strip_deprecated(old.values[sym]) == strip_deprecated(new.values[sym]):
                deprecations.append(
                    f"{name}: {_deprecation_kind(old.values[sym], new.values[sym])} {sym}"
                    f"\n    OLD {old.values[sym][:160]}\n    NEW {new.values[sym][:160]}"
                )
                continue
            if (
                name == VERSION_MODULE
                and sym.replace("_", "").lower() == "qummyversion"
                and VERSION_VALUE.fullmatch(old.values[sym])
                and VERSION_VALUE.fullmatch(new.values[sym])
            ):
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
        target = resolve_reexported(name, sym, "types", new_modules)
        if target is not None and new_modules is not None:
            before = len(failures)
            _diff_type_sym(
                name, sym, old.types[sym], new_modules[target].types[sym],
                failures, additions, default_changes, deprecations,
            )
            if len(failures) == before and relocated is not None:
                relocated.append(f"{name}: relocated type {sym} -> {target} (re-exported)")
        else:
            note = DEPRECATION_NOTE if "deprecated" in old.types[sym].sig else ""
            failures.append(f"{name}: removed type {sym}{note}")
    for sym in sorted(set(new.types) - set(old.types)):
        additions.append(f"{name}: added type {sym}")
    for sym in sorted(set(old.types) & set(new.types)):
        _diff_type_sym(
            name, sym, old.types[sym], new.types[sym],
            failures, additions, default_changes, deprecations,
        )
    return failures, additions, default_changes, deprecations


def apply_waivers(
    failures: list[str],
    baseline_ref: str,
    waivers_data: dict[str, dict],
) -> tuple[list[str], list[str]]:
    """Split `failures` into (unwaived, waived) by exact line match for `baseline_ref`."""
    entry = waivers_data.get(baseline_ref)
    if not entry:
        return failures, []
    allowed = set(entry.get("allow", []))
    remaining: list[str] = []
    waived: list[str] = []
    for item in failures:
        if item in allowed:
            waived.append(item)
        else:
            remaining.append(item)
    return remaining, waived


def self_test() -> int:
    """Run the companion unittest suite in tests/test_api_surface_gate.py."""
    import unittest

    suite = unittest.defaultTestLoader.discover(
        str(pathlib.Path(__file__).resolve().parent),
        pattern="test_api_surface_gate.py",
    )
    if suite.countTestCases() == 0:
        print(
            "self-test FAIL: no tests found in test_api_surface_gate.py",
            file=sys.stderr,
        )
        return 1
    result = unittest.TextTestRunner(verbosity=1).run(suite)
    return 0 if result.wasSuccessful() else 1


DEFAULT_WAIVERS = pathlib.Path(__file__).resolve().parent / "api_surface_waivers.json"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("old", nargs="?", help="baseline ref (tag, branch, or SHA)")
    parser.add_argument("new", nargs="?", help="candidate ref")
    parser.add_argument("--repo", default=str(pathlib.Path(__file__).resolve().parent.parent))
    parser.add_argument(
        "--waivers",
        default=str(DEFAULT_WAIVERS),
        help="JSON file of exact breaking-line waivers keyed by baseline ref",
    )
    parser.add_argument(
        "--no-waivers",
        action="store_true",
        help="ignore waivers and report every breaking diff",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="run parser fixtures against synthetic modules and exit",
    )
    args = parser.parse_args()

    if args.self_test:
        return self_test()
    if not args.old or not args.new:
        parser.error("old and new refs are required unless --self-test is given")

    waivers_data: dict[str, dict] = {}
    if not args.no_waivers and args.waivers:
        wpath = pathlib.Path(args.waivers)
        if wpath.is_file():
            waivers_data = json.loads(wpath.read_text(encoding="utf-8"))

    with tempfile.TemporaryDirectory() as tmp:
        old_dir = pathlib.Path(tmp, "old")
        new_dir = pathlib.Path(tmp, "new")
        old_dir.mkdir()
        new_dir.mkdir()
        old = extract(args.repo, args.old, old_dir)
        all_new = extract(args.repo, args.new, new_dir)
    old = {p: s for p, s in old.items() if not p.startswith(PRIVATE_PREFIX)}
    new = {p: s for p, s in all_new.items() if p in PUBLIC_MODULES}
    unlisted = sorted(
        p for p in all_new if p not in new and not p.startswith(PRIVATE_PREFIX)
    )

    failures: list[str] = []
    additions: list[str] = []
    default_changes: list[str] = []
    deprecations: list[str] = []
    relocated: list[str] = []
    for module in sorted(set(old) | set(new)):
        if module not in new:
            failures.append(f"{module}: module removed")
        elif module not in old:
            surface = new[module]
            additions.append(
                f"{module}: added module ({surface.total()} exported symbols)"
            )
        else:
            f, a, d, dep = diff_module(
                module, old[module], new[module],
                new_modules=all_new, relocated=relocated,
            )
            failures.extend(f)
            additions.extend(a)
            default_changes.extend(d)
            deprecations.extend(dep)

    failures, waived = apply_waivers(failures, args.old, waivers_data)
    failures.extend(
        f"{module}: not in PUBLIC_MODULES; list it or move it under {PRIVATE_PREFIX}"
        for module in unlisted
    )

    # Unparsed export shapes are never waivable (fail-closed).
    for side, modules in (("baseline", old), ("candidate", new)):
        for module in sorted(modules):
            for sym in modules[module].unknown:
                failures.append(
                    f"{module}: unparsed export shape {sym} ({side}); "
                    "the parser does not know this declaration form. Update "
                    "the gate before merging"
                )

    old_total = sum(s.total() for s in old.values())
    new_total = sum(s.total() for s in new.values())
    print(f"{args.old}: {old_total} exported symbols in {len(old)} modules")
    print(f"{args.new}: {new_total} exported symbols in {len(new)} modules")
    print(f"added ({len(additions)}):")
    for line in additions:
        print(f"  {line}")
    print(f"relocated ({len(relocated)}):")
    for line in relocated:
        print(f"  {line}")
    print(f"default-changed ({len(default_changes)}):")
    for line in default_changes:
        print(f"  {line}")
    print(f"deprecated ({len(deprecations)}):")
    for line in deprecations:
        print(f"  {line}")
    if waived:
        print(f"waived ({len(waived)} for baseline {args.old}):")
        for line in waived:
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
