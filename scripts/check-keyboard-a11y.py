#!/usr/bin/env python3
"""Static keyboard accessibility gate for ETAF packages and applications.

Checks primitive Host nodes (`box', `flex', `row', `column', `text', `image')
constructed via `(etaf-view ...)' or `(etaf-node ...)' to ensure every
interactive `:on-press' target declares `:tab-index' (e.g. `:tab-index 0' for
keyboard Tab/direction reachability, or explicit `:tab-index -1' when driven
exclusively by another keyboard shortcut or pointer-only chrome) unless marked
`:role 'presentation' (e.g. modal backdrop scrims).
"""

from __future__ import annotations

import argparse
import json
import pathlib
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from elisp_sexp import Atom, SexpList, Token, atom_name, parse, quoted_symbol, tokenize

PRIMITIVES = frozenset({"box", "flex", "row", "column", "text", "image"})
# Pre-existing active files with pending keyboard-a11y migration (shrink-only
# ratchet applied only under `--active-only`; explicit path checks still report them).
LEGACY_ACTIVE_EXEMPT = frozenset({
    "apps/etaf-desktop/lisp/etaf-desktop-runtime.el",
    "apps/etaf-org/lisp/etaf-org-nodes.el",
})


def collect_plist_keywords(expr) -> dict[str, object]:
    """Extract keyword -> value pairs from a plist expression (list/append/quoted)."""
    result: dict[str, object] = {}

    def scan_seq(items: list) -> None:
        i = 0
        while i < len(items):
            name = atom_name(items[i])
            if name and name.startswith(":"):
                val = items[i + 1] if i + 1 < len(items) else None
                result[name] = val
                i += 2
            else:
                i += 1

    def walk(node) -> None:
        if not isinstance(node, SexpList) or not node.items:
            return
        head = atom_name(node.items[0])
        if head in ("list", "list*"):
            scan_seq(node.items[1:])
        elif head in ("'", "`") and len(node.items) == 2 and isinstance(node.items[1], SexpList):
            scan_seq(node.items[1].items)
        elif head == "append":
            for arg in node.items[1:]:
                walk(arg)
        elif head in ("when", "unless", "when-let", "when-let*", "if-let", "if-let*"):
            for arg in node.items[2:]:
                walk(arg)
        elif head in ("if",):
            for arg in node.items[2:]:
                walk(arg)
        elif head in ("cond",):
            for clause in node.items[1:]:
                if isinstance(clause, SexpList):
                    for arg in clause.items[1:]:
                        walk(arg)
        elif head in ("and", "or"):
            for arg in node.items[1:]:
                walk(arg)
        elif head in ("let", "let*"):
            for arg in node.items[2:]:
                walk(arg)
        elif head == "plist-put" and len(node.items) >= 4:
            walk(node.items[1])
            k = atom_name(node.items[2])
            if k and k.startswith(":"):
                result[k] = node.items[3]

    walk(expr)
    return result


def collect_view_head_keywords(items: list) -> dict[str, object]:
    """Extract leading `:key val` pairs from an `(etaf-view ...)` primitive form."""
    result: dict[str, object] = {}
    i = 1
    while i < len(items):
        name = atom_name(items[i])
        if name and name.startswith(":"):
            val = items[i + 1] if i + 1 < len(items) else None
            result[name] = val
            i += 2
        else:
            break
    return result


def is_nil_expr(node) -> bool:
    return atom_name(node) == "nil"


def is_presentation_role(node) -> bool:
    return quoted_symbol(node) == "presentation" or atom_name(node) == "presentation"


def has_ignore_comment(lines: list[str], line_no: int) -> bool:
    for idx in (line_no - 1, line_no - 2):
        if 0 <= idx < len(lines) and "a11y-ignore:" in lines[idx]:
            return True
    return False


def check_file(path: pathlib.Path) -> list[tuple[pathlib.Path, int, str]]:
    text = path.read_text(encoding="utf-8")
    lines = text.splitlines()
    tokens = tokenize(text)
    forms = parse(tokens)
    violations: list[tuple[pathlib.Path, int, str]] = []

    def check_props(tag: str, props: dict[str, object], line_no: int) -> None:
        if ":on-press" not in props or is_nil_expr(props[":on-press"]):
            return
        if ":tab-index" in props:
            return
        if ":role" in props and is_presentation_role(props[":role"]):
            return
        if has_ignore_comment(lines, line_no):
            return
        violations.append(
            (
                path,
                line_no,
                f"primitive `{tag}' has :on-press without :tab-index "
                f"(add :tab-index 0 for keyboard reachability, :tab-index -1 if "
                f"driven by another shortcut, or :role 'presentation for backdrop)",
            )
        )

    def walk(node, in_view: bool = False) -> None:
        if not isinstance(node, SexpList) or not node.items:
            return
        if node.kind == "vec":
            for child in node.items:
                walk(child, in_view=in_view)
            return
        head = atom_name(node.items[0])
        if head == "etaf-view":
            for child in node.items[1:]:
                walk(child, in_view=True)
            return
        if head == "etaf-define-component":
            # Scan `:view` clauses in view mode and other clauses normally.
            i = 1
            while i < len(node.items):
                if atom_name(node.items[i]) == ":view" and i + 1 < len(node.items):
                    walk(node.items[i + 1], in_view=True)
                    i += 2
                else:
                    walk(node.items[i], in_view=False)
                    i += 1
            return
        if head == "etaf-node" and len(node.items) >= 3:
            tag = quoted_symbol(node.items[1])
            if tag in PRIMITIVES:
                props = collect_plist_keywords(node.items[2])
                check_props(tag, props, node.line)
            for child in node.items[1:]:
                walk(child, in_view=False)
            return
        if head == "expr" and in_view:
            for child in node.items[1:]:
                walk(child, in_view=False)
            return
        if in_view and head in PRIMITIVES:
            props = collect_view_head_keywords(node.items)
            check_props(head, props, node.line)
            # Recurse into prop values (not in view mode) and children (in view mode).
            i = 1
            while i < len(node.items):
                name = atom_name(node.items[i])
                if name and name.startswith(":"):
                    if i + 1 < len(node.items):
                        walk(node.items[i + 1], in_view=False)
                    i += 2
                else:
                    break
            while i < len(node.items):
                walk(node.items[i], in_view=True)
                i += 1
            return
        for child in node.items:
            walk(child, in_view=in_view)

    for form in forms:
        walk(form, in_view=False)

    return violations


def discover_files(root: pathlib.Path, paths: list[str], active_only: bool = False) -> list[pathlib.Path]:
    if paths:
        out: list[pathlib.Path] = []
        for p in paths:
            candidate = pathlib.Path(p)
            if not candidate.is_absolute():
                candidate = root / candidate
            if candidate.is_file():
                out.append(candidate)
            elif candidate.is_dir():
                out.extend(sorted(candidate.rglob("*.el")))
        return [f for f in out if "/tests/" not in f.as_posix() and "/examples/" not in f.as_posix()]

    incubating_paths: set[str] = set()
    if active_only:
        ws = root / "workspace.json"
        if ws.is_file():
            try:
                pkgs = json.loads(ws.read_text(encoding="utf-8")).get("packages") or {}
                for meta in pkgs.values():
                    if isinstance(meta, dict) and meta.get("status") == "incubating" and isinstance(meta.get("path"), str):
                        incubating_paths.add(meta["path"].rstrip("/") + "/")
            except (OSError, ValueError):
                pass

    patterns = [
        "core/packages/*/lisp/*.el",
        "apps/*/lisp/*.el",
        "games/*/lisp/*.el",
    ]
    files: list[pathlib.Path] = []
    for pat in patterns:
        for candidate in sorted(root.glob(pat)):
            rel = candidate.relative_to(root).as_posix()
            if incubating_paths and any(rel.startswith(prefix) for prefix in incubating_paths):
                continue
            if active_only and rel in LEGACY_ACTIVE_EXEMPT:
                continue
            files.append(candidate)
    return files


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Check ETAF primitive :on-press keyboard reachability.")
    parser.add_argument(
        "--workspace",
        default=".",
        help="Workspace root directory (default: current directory).",
    )
    parser.add_argument(
        "--active-only",
        action="store_true",
        help="Skip packages marked status=incubating in workspace.json.",
    )
    parser.add_argument(
        "paths",
        nargs="*",
        help="Optional specific files or package directories to check.",
    )
    args = parser.parse_args(argv)
    root = pathlib.Path(args.workspace).resolve()
    files = discover_files(root, args.paths, active_only=args.active_only)
    all_violations: list[tuple[pathlib.Path, int, str]] = []
    for f in files:
        all_violations.extend(check_file(f))

    if all_violations:
        for path, line_no, msg in all_violations:
            rel = path.relative_to(root) if path.is_relative_to(root) else path
            print(f"{rel}:{line_no}: {msg}")
        print(
            f"\ncheck-keyboard-a11y: {len(all_violations)} violation(s) across {len(files)} file(s)",
            file=sys.stderr,
        )
        return 1

    print(f"check-keyboard-a11y: OK ({len(files)} file(s) scanned, 0 violations)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
