#!/usr/bin/env python3
"""Form-control keyboard accessibility gate for ETAF packages and applications.

Checks primitive Host nodes (`box', `flex', `row', `column', `text', `image')
that declare an explicit interactive form-control `:role' (`textbox',
`searchbox', `checkbox', `switch', `radio', `combobox', `listbox', `slider',
`spinbutton') and `:on-press' to ensure they declare `:tab-index'.  Ordinary
cards, list rows, `#tag' chips, pin icons and toolbar chrome use mouse
`:on-press' paired with static `keymap' shortcuts and `M-f' quick-jump hints
without polluting the `Tab' ring.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from elisp_sexp import SexpList, atom_name, parse, quoted_symbol, tokenize

PRIMITIVES = frozenset({"box", "flex", "row", "column", "text", "image"})
FORM_ROLES = frozenset(
    {
        "textbox",
        "searchbox",
        "checkbox",
        "switch",
        "radio",
        "combobox",
        "listbox",
        "slider",
        "spinbutton",
    }
)


def collect_plist_keywords(expr) -> dict[str, object]:
    """Extract keyword -> value pairs from a plist expression."""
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
        elif head in ("append", "and", "or"):
            for arg in node.items[1:]:
                walk(arg)
        elif head in ("when", "unless", "when-let", "when-let*", "if-let", "if-let*", "if", "let", "let*"):
            for arg in node.items[2:]:
                walk(arg)
        elif head == "cond":
            for clause in node.items[1:]:
                if isinstance(clause, SexpList):
                    for arg in clause.items[1:]:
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
            result[name] = items[i + 1] if i + 1 < len(items) else None
            i += 2
        else:
            break
    return result


def extract_role_name(node) -> str | None:
    sym = quoted_symbol(node) or atom_name(node)
    if not sym:
        return None
    if sym.startswith('"') and sym.endswith('"'):
        return sym[1:-1]
    return sym


def has_ignore_comment(lines: list[str], line_no: int) -> bool:
    for idx in (line_no - 1, line_no - 2):
        if 0 <= idx < len(lines) and "a11y-ignore:" in lines[idx]:
            return True
    return False


def check_file(path: pathlib.Path) -> list[tuple[pathlib.Path, int, str]]:
    text = path.read_text(encoding="utf-8")
    lines = text.splitlines()
    forms = parse(tokenize(text))
    violations: list[tuple[pathlib.Path, int, str]] = []

    def check_props(tag: str, props: dict[str, object], line_no: int) -> None:
        if ":on-press" not in props or atom_name(props[":on-press"]) == "nil":
            return
        role = extract_role_name(props.get(":role"))
        if role not in FORM_ROLES:
            return
        if ":tab-index" in props or has_ignore_comment(lines, line_no):
            return
        violations.append(
            (
                path,
                line_no,
                f"form control `{tag}' (:role {role}) has :on-press without :tab-index",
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
                check_props(tag, collect_plist_keywords(node.items[2]), node.line)
            for child in node.items[1:]:
                walk(child, in_view=False)
            return
        if head == "expr" and in_view:
            for child in node.items[1:]:
                walk(child, in_view=False)
            return
        if in_view and head in PRIMITIVES:
            check_props(head, collect_view_head_keywords(node.items), node.line)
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

    files: list[pathlib.Path] = []
    for pat in ("core/packages/*/lisp/*.el", "apps/*/lisp/*.el", "games/*/lisp/*.el"):
        for candidate in sorted(root.glob(pat)):
            rel = candidate.relative_to(root).as_posix()
            if incubating_paths and any(rel.startswith(prefix) for prefix in incubating_paths):
                continue
            files.append(candidate)
    return files


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Check ETAF form-control :tab-index reachability.")
    parser.add_argument("--workspace", default=".", help="Workspace root directory.")
    parser.add_argument("--active-only", action="store_true", help="Skip incubating packages.")
    parser.add_argument("--audit-keys", action="store_true", help="Accepted for CLI compatibility.")
    parser.add_argument("paths", nargs="*", help="Optional files or directories.")
    args = parser.parse_args(argv)
    root = pathlib.Path(args.workspace).resolve()
    files = discover_files(root, args.paths, active_only=args.active_only)
    violations: list[tuple[pathlib.Path, int, str]] = []
    for f in files:
        violations.extend(check_file(f))
    if violations:
        for path, line_no, msg in violations:
            rel = path.relative_to(root) if path.is_relative_to(root) else path
            print(f"{rel}:{line_no}: {msg}")
        print(
            f"\ncheck-keyboard-a11y: {len(violations)} violation(s) across {len(files)} file(s)",
            file=sys.stderr,
        )
        return 1
    print(f"check-keyboard-a11y: OK ({len(files)} file(s) scanned, 0 violations)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
