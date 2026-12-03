#!/usr/bin/env python3
"""Static AST linter for workspace Elisp engineering invariants.

Replaces unstructured prose rules with executable checks over Emacs Lisp source:
  1. lexical-binding: every maintained .el file declares `lexical-binding: t`.
  2. view-font-size: app/game views avoid `:font-size` (shrink-only legacy ratchet).
  3. app-open-mode-line: `(etaf-app-open ...)` explicitly passes `:mode-line`
     (shrink-only legacy ratchet for pre-existing call sites).
  4. display-capabilities: ETAF apps/games use `etaf-display-capabilities`
     instead of bare `(display-graphic-p)`.
  5. no-emulation-keymap: apps/games do not touch `emulation-mode-map-alists`.
  6. no-cg-in-keys: `:keys` declarations never bind `"C-g"`.
  7. face-attribute-4arg: reject `(face-attribute FACE ATTR nil FRAME)` arg-order bug.
  8. cl-defstruct-generic-slot: reject `(:conc-name nil)` structs claiming
     generic slot names (`keymap`, `map`, `state`, ...).
  9. replace-regexp-match-data: lambda REP in `replace-regexp-in-string` does not
     clobber match-data outside `save-match-data`.
 10. call-process-stderr-buffer: `(call-process ... (list OUT STDERR))` never passes
     `t` or a buffer symbol as STDERR (Emacs expects a filename or nil).
 11. encode-coding-nocopy: reject `(encode-coding-string STR CODING t)` mixing
     unibyte/multibyte strings across dynamic module boundaries.
 12. native-event-sync-prompt: `:on-native-event` handlers never invoke blocking
     minibuffer prompts outside a deferred timer.
 13. no-fullwidth-space-indent: view strings never use U+3000 fullwidth spaces.
 14. emacs29-string-pixel-width-2arg: reject 2-arg `(string-pixel-width STR BUF)`
     outside `ebox-measure.el` (Emacs 30+ only; breaks Emacs 29).
 15. autoload-interactive-mismatch: explicit `;;;###autoload (autoload 'SYM ... t)`
     cookies must match genuinely interactive definitions (shrink-only ratchet).
 16. docstring-width-80: runtime defun/defmacro docstrings stay <= 80 columns
     so `byte-compile-error-on-warn` passes cleanly (shrink-only ratchet).
"""
from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from elisp_sexp import Atom, SexpList, atom_name, parse, tokenize

SKIP_PARTS = frozenset({".git", ".jj", "vendor", "node_modules", "site", "fixtures", "__pycache__", "build", "dist", "target"})

GENERIC_STRUCT_SLOTS = frozenset({
    "keymap", "map", "state", "buffer", "window", "frame", "name", "type", "value", "id",
})
MATCH_DATA_CLOBBERERS = frozenset({
    "string-match", "string-match-p", "string-trim", "string-trim-left",
    "string-trim-right", "string-replace",
})
SYNC_MINIBUFFER_PROMPTS = frozenset({
    "y-or-n-p", "yes-or-no-p", "read-string", "read-passwd",
    "read-char-choice", "read-file-name", "completing-read",
})
DEFER_FORMS = frozenset({"run-at-time", "run-with-timer", "run-with-idle-timer"})

# Shrink-only legacy / document-typography exceptions: pre-existing sites are
# tolerated; zero new app/game views may introduce `:font-size` without explicit
# `; font-size-allow:` rationale.
LEGACY_VIEW_FONT_SIZE_FILES = frozenset({
    "apps/etaf-md/lisp/etaf-md-views.el",
    "apps/etaf-ncm/lisp/etaf-ncm-views.el",
    "apps/etaf-org/lisp/etaf-org-views.el",
    "apps/etaf-pomodoro/lisp/etaf-pomodoro-views.el",
})
LEGACY_APP_OPEN_OMITTED_MODE_LINE_FILES = frozenset({
    "apps/etaf-pomodoro/lisp/etaf-pomodoro-app.el",
    "apps/etaf-rss/lisp/etaf-rss-app.el",
    "apps/etaf-telega/lisp/etaf-telega-app.el",
    "apps/etaf-weread/lisp/etaf-weread-app.el",
})
LEGACY_AUTOLOAD_INTERACTIVE_FILES = frozenset({
    "apps/etaf-bili/etaf-bili.el",
    "apps/etaf-desktop/etaf-desktop.el",
    "apps/etaf-ncm/etaf-ncm.el",
    "apps/etaf-pomodoro/etaf-pomodoro.el",
    "apps/etaf-rss/etaf-rss.el",
    "apps/etaf-telega/etaf-telega.el",
    "core/packages/etaf-posframe/etaf-posframe.el",
    "games/etaf-tanks/etaf-tanks.el",
    "games/etaf-xiangqi/etaf-xiangqi.el",
})
LEGACY_WIDE_DOCSTRING_FILES = frozenset({
    "apps/etaf-rss/lisp/etaf-rss-miniflux.el",
})
AUTOLOAD_COOKIE_RE = re.compile(
    r"^;;;###autoload\s+\(autoload\s+'([^\s()]+)\s+\"[^\"]+\"\s+\S+\s+(t|nil)\)",
    re.M,
)
DEFUN_LIKE_FORMS = frozenset({"defun", "cl-defun", "defmacro", "cl-defmacro", "defsubst"})


def _has_inline_opt_out(lines: list[str], line_no: int, marker: str) -> bool:
    for idx in (line_no - 1, line_no - 2):
        if 0 <= idx < len(lines) and marker in lines[idx]:
            return True
    return False


def _is_string_atom(node) -> bool:
    return isinstance(node, Atom) and node.kind == "str"


def _string_content(node) -> str:
    raw = node.value
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        return raw[1:-1]
    return raw


def _contains_cg_binding(node) -> int | None:
    if _is_string_atom(node) and _string_content(node) == "C-g":
        return node.line
    if isinstance(node, SexpList):
        for child in node.items:
            hit = _contains_cg_binding(child)
            if hit is not None:
                return hit
    return None


def _find_match_data_clobber(node) -> tuple[int, str] | None:
    if not isinstance(node, SexpList) or not node.items:
        return None
    head = atom_name(node.items[0])
    if head == "save-match-data":
        return None
    if head in MATCH_DATA_CLOBBERERS:
        return (node.line, head)
    for child in node.items:
        hit = _find_match_data_clobber(child)
        if hit is not None:
            return hit
    return None


def _find_sync_prompt(node) -> tuple[int, str] | None:
    if not isinstance(node, SexpList) or not node.items:
        return None
    head = atom_name(node.items[0])
    if head in DEFER_FORMS:
        return None
    if head in SYNC_MINIBUFFER_PROMPTS:
        return (node.line, head)
    for child in node.items:
        hit = _find_sync_prompt(child)
        if hit is not None:
            return hit
    return None


def _load_workspace_meta(root: pathlib.Path) -> tuple[set[str], set[str]]:
    """Return (incubating_prefixes, non_etaf_app_prefixes) from workspace.json + entry headers."""
    incubating: set[str] = set()
    non_etaf_apps: set[str] = set()
    ws = root / "workspace.json"
    if not ws.is_file():
        return incubating, non_etaf_apps
    try:
        pkgs = json.loads(ws.read_text(encoding="utf-8")).get("packages") or {}
    except (OSError, ValueError):
        return incubating, non_etaf_apps
    for name, meta in pkgs.items():
        if not isinstance(meta, dict) or not isinstance(meta.get("path"), str):
            continue
        rel = meta["path"].rstrip("/")
        if meta.get("status") == "incubating":
            incubating.add(rel + "/")
        if rel.startswith(("apps/", "games/")):
            entry = root / rel / f"{name}.el"
            if entry.is_file():
                head = entry.read_text(encoding="utf-8", errors="replace")
                req = re.search(r"^;; Package-Requires: (.+)$", head, re.M)
                if not req or not re.search(r"\((?:etaf|etaf-ui|etaf-gamekit)\s+\"", req.group(1)):
                    non_etaf_apps.add(rel + "/")
    return incubating, non_etaf_apps


def check_lexical_binding(rel: str, text: str) -> list[tuple[str, int, str]]:
    if rel.endswith("-pkg.el"):
        return []
    head = "\n".join(text.splitlines()[:2])
    if "no-byte-compile: t" in head and "Generated" in head:
        return []
    if "lexical-binding: t" not in head:
        return [(rel, 1, "missing `lexical-binding: t` cookie in file header")]
    return []


def check_runtime_ast(
    rel: str,
    text: str,
    *,
    is_app_or_game: bool = False,
    is_etaf_app_or_game: bool = False,
    is_incubating: bool = False,
) -> list[tuple[str, int, str]]:
    lines = text.splitlines()
    forms = parse(tokenize(text))
    violations: list[tuple[str, int, str]] = []

    def add(line: int, rule: str, msg: str) -> None:
        violations.append((rel, line, f"[{rule}] {msg}"))

    def walk(node, in_view: bool = False) -> None:
        if not isinstance(node, SexpList) or not node.items:
            if in_view and _is_string_atom(node) and "\u3000" in _string_content(node):
                if not _has_inline_opt_out(lines, node.line, "u3000-allow:"):
                    add(node.line, "no-fullwidth-space-indent",
                        "avoid U+3000 fullwidth space in view strings; use ASCII spaces")
            return

        if node.kind == "vec":
            for child in node.items:
                walk(child, in_view=in_view)
            return

        head = atom_name(node.items[0])

        # Track view context for :font-size and U+3000 checks.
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
            # Props plist is checked in view context; children are ordinary Elisp
            # expressions that may construct nested `etaf-node' calls.
            walk(node.items[2], in_view=True)
            for child in node.items[3:]:
                walk(child, in_view=False)
            return

        # Rule 2: no :font-size in app/game views.
        if in_view and is_app_or_game and rel not in LEGACY_VIEW_FONT_SIZE_FILES:
            for item in node.items:
                if atom_name(item) == ":font-size":
                    if not _has_inline_opt_out(lines, item.line, "font-size-allow:"):
                        add(item.line, "view-font-size",
                            "avoid `:font-size` in app/game views; express hierarchy via color, weight, and spacing")

        # Rule 3: explicit :mode-line in etaf-app-open.
        if head == "etaf-app-open" and is_app_or_game and rel not in LEGACY_APP_OPEN_OMITTED_MODE_LINE_FILES:
            keys = {atom_name(it) for it in node.items[1:] if atom_name(it) and atom_name(it).startswith(":")}
            if ":mode-line" not in keys:
                add(node.line, "app-open-mode-line",
                    "`etaf-app-open` must pass `:mode-line t` (or explicit `:mode-line nil` for frameless overlays)")

        # Rule 4: no bare (display-graphic-p) in active ETAF apps/games.
        if head == "display-graphic-p" and is_etaf_app_or_game and not is_incubating:
            if not _has_inline_opt_out(lines, node.line, "display-graphic-allow:"):
                add(node.line, "display-capabilities",
                    "use `etaf-display-capabilities` instead of bare `(display-graphic-p)` in ETAF apps/games")

        # Rule 5: no emulation-mode-map-alists in apps/games.
        if is_app_or_game:
            for item in node.items:
                if atom_name(item) == "emulation-mode-map-alists":
                    add(item.line, "no-emulation-keymap",
                        "apps/games must declare shortcuts via root Host `:keys`, not `emulation-mode-map-alists`")

        # Rule 6: no "C-g" in :keys declarations.
        for i, item in enumerate(node.items):
            if atom_name(item) == ":keys" and i + 1 < len(node.items):
                cg_line = _contains_cg_binding(node.items[i + 1])
                if cg_line is not None and not _has_inline_opt_out(lines, cg_line, "cg-allow:"):
                    add(cg_line, "no-cg-in-keys",
                        "`C-g` is reserved for native Emacs quit and must never be bound in `:keys`")

        # Rule 7: (face-attribute FACE ATTR nil FRAME) 4-arg bug.
        if head == "face-attribute" and len(node.items) >= 5:
            arg3 = atom_name(node.items[3])
            arg4 = node.items[4]
            arg4_name = atom_name(arg4)
            is_quoted = isinstance(arg4, SexpList) and arg4.items and atom_name(arg4.items[0]) == "'"
            if arg3 == "nil" and arg4_name not in ("t", "nil") and not is_quoted:
                if not _has_inline_opt_out(lines, node.line, "face-attribute-allow:"):
                    add(node.line, "face-attribute-4arg",
                        "3rd arg of `face-attribute` is FRAME, 4th is INHERIT; pass `(face-attribute FACE ATTR FRAME)` instead of `nil FRAME`")

        # Rule 8: cl-defstruct with (:conc-name nil) colliding on generic slot names.
        if head == "cl-defstruct" and len(node.items) >= 3:
            struct_head = node.items[1]
            conc_nil = False
            if isinstance(struct_head, SexpList):
                for opt in struct_head.items[1:]:
                    if (isinstance(opt, SexpList) and len(opt.items) >= 2
                            and atom_name(opt.items[0]) == ":conc-name"
                            and atom_name(opt.items[1]) == "nil"):
                        conc_nil = True
            if conc_nil:
                for slot in node.items[2:]:
                    if _is_string_atom(slot):
                        continue
                    sname = atom_name(slot) if isinstance(slot, Atom) else (
                        atom_name(slot.items[0]) if isinstance(slot, SexpList) and slot.items else None
                    )
                    if sname in GENERIC_STRUCT_SLOTS:
                        add(slot.line, "cl-defstruct-generic-slot",
                            f"`cl-defstruct` with `(:conc-name nil)` claims colliding global slot `{sname}`; keep a prefixed :conc-name or specific slot name")

        # Rule 9: replace-regexp-in-string lambda REP clobbering match-data.
        if head == "replace-regexp-in-string" and len(node.items) >= 3:
            rep = node.items[2]
            if isinstance(rep, SexpList) and rep.items and atom_name(rep.items[0]) == "lambda":
                hit = _find_match_data_clobber(rep)
                if hit is not None:
                    add(hit[0], "replace-regexp-match-data",
                        f"lambda REP in `replace-regexp-in-string` calls `{hit[1]}` without `save-match-data`")

        # Rule 10: call-process stderr must be a filename or nil, not a buffer or t.
        if head == "call-process" and len(node.items) >= 4:
            dest = node.items[3]
            if isinstance(dest, SexpList) and len(dest.items) >= 3 and atom_name(dest.items[0]) == "list":
                stderr_arg = dest.items[2]
                sn = atom_name(stderr_arg)
                if sn and (sn == "t" or "buf" in sn.lower()):
                    if not _has_inline_opt_out(lines, stderr_arg.line, "call-process-allow:"):
                        add(stderr_arg.line, "call-process-stderr-buffer",
                            f"`call-process` stderr destination `{sn}` must be a file path string or nil, not a buffer")

        # Rule 11: encode-coding-string NOCOPY=t mixes unibyte/multibyte.
        if head == "encode-coding-string" and len(node.items) >= 4 and atom_name(node.items[3]) == "t":
            if not _has_inline_opt_out(lines, node.line, "nocopy-allow:"):
                add(node.line, "encode-coding-nocopy",
                    "`(encode-coding-string STR CODING t)` returns mixed multibyte/unibyte strings; omit NOCOPY=t")

        # Rule 12: no synchronous minibuffer prompts inside :on-native-event.
        for i, item in enumerate(node.items):
            if atom_name(item) == ":on-native-event" and i + 1 < len(node.items):
                hit = _find_sync_prompt(node.items[i + 1])
                if hit is not None:
                    add(hit[0], "native-event-sync-prompt",
                        f"`:on-native-event` calls blocking `{hit[1]}` inside process filter; defer with `(run-at-time 0 nil ...)`")

        # Rule 14: 2-arg (string-pixel-width STR BUF) is Emacs 30+ only.
        if head == "string-pixel-width" and len(node.items) >= 3:
            if rel != "core/packages/ebox/lisp/ebox-measure.el" and not _has_inline_opt_out(lines, node.line, "string-pixel-width-allow:"):
                add(node.line, "emacs29-string-pixel-width-2arg",
                    "2-arg `(string-pixel-width STR BUF)` fails on Emacs 29; probe arity or use `ebox`/single-arg fallback")

        if head == "expr" and in_view:
            for child in node.items[1:]:
                walk(child, in_view=False)
            return

        for child in node.items:
            walk(child, in_view=in_view)

    # Rule 16: docstring width <= 80 columns on runtime definitions.
    if rel not in LEGACY_WIDE_DOCSTRING_FILES:
        for form in forms:
            if (isinstance(form, SexpList) and len(form.items) >= 4
                    and atom_name(form.items[0]) in DEFUN_LIKE_FORMS):
                doc_node = form.items[3]
                if _is_string_atom(doc_node):
                    raw = _string_content(doc_node)
                    unescaped = raw.replace('\\"', '"').replace('\\\\', '\\')
                    for dline in unescaped.splitlines():
                        if len(dline) > 80 and "http://" not in dline and "https://" not in dline:
                            add(doc_node.line, "docstring-width-80",
                                f"docstring line for `{atom_name(form.items[1])}` is {len(dline)} chars (> 80); wrap for `byte-compile-error-on-warn`")
                            break

    for form in forms:
        walk(form, in_view=False)

    return violations


def check_autoload_interactive(root: pathlib.Path, entry: pathlib.Path) -> list[tuple[str, int, str]]:
    """Rule 15: explicit autoload interactive flag must match defun/cl-defun."""
    rel = entry.relative_to(root).as_posix()
    if rel in LEGACY_AUTOLOAD_INTERACTIVE_FILES:
        return []
    text = entry.read_text(encoding="utf-8", errors="replace")
    cookies: dict[str, tuple[bool, int]] = {}
    for m in AUTOLOAD_COOKIE_RE.finditer(text):
        cookies[m.group(1)] = (m.group(2) == "t", text[:m.start()].count("\n") + 1)
    if not cookies:
        return []
    defs: dict[str, bool] = {}
    pkg_dir = entry.parent
    for f in [entry] + sorted((pkg_dir / "lisp").glob("*.el")):
        if not f.is_file():
            continue
        for form in parse(tokenize(f.read_text(encoding="utf-8", errors="replace"))):
            if isinstance(form, SexpList) and len(form.items) >= 4 and atom_name(form.items[0]) in ("defun", "cl-defun"):
                sym = atom_name(form.items[1])
                if sym in cookies:
                    has_int = any(
                        isinstance(it, SexpList) and it.items and atom_name(it.items[0]) == "interactive"
                        for it in form.items[3:6]
                    )
                    defs[sym] = has_int
    out: list[tuple[str, int, str]] = []
    for sym, (al_int, line) in cookies.items():
        if sym in defs and defs[sym] != al_int:
            expected = "t" if defs[sym] else "nil"
            out.append((
                rel, line,
                f"[autoload-interactive-mismatch] autoload for `{sym}` declares interactive={al_int} "
                f"but definition has interactive={defs[sym]}; use `{expected}`",
            ))
    return out


def check_workspace(root: pathlib.Path, paths: list[str] | None = None) -> tuple[list[tuple[str, int, str]], int]:
    root = root.resolve()
    incubating, non_etaf_apps = _load_workspace_meta(root)
    violations: list[tuple[str, int, str]] = []

    if paths:
        files: list[pathlib.Path] = []
        for raw in paths:
            p = pathlib.Path(raw)
            if not p.is_absolute():
                p = root / p
            if p.is_file() and p.suffix == ".el":
                files.append(p)
            elif p.is_dir():
                files.extend(sorted(c for c in p.rglob("*.el") if not (set(c.relative_to(root).parts) & SKIP_PARTS)))
    else:
        files = sorted(
            p for p in root.rglob("*.el")
            if p.is_file() and not (set(p.relative_to(root).parts) & SKIP_PARTS)
        )

    for p in files:
        rel = p.relative_to(root).as_posix()
        text = p.read_text(encoding="utf-8", errors="replace")
        violations.extend(check_lexical_binding(rel, text))

        parts = pathlib.PurePosixPath(rel).parts
        is_runtime = (
            (len(parts) >= 4 and parts[0] == "core" and parts[1] == "packages" and (len(parts) == 4 or parts[3] == "lisp"))
            or (len(parts) >= 3 and parts[0] in ("libs", "apps", "games") and (len(parts) == 3 or parts[2] == "lisp"))
        )
        if is_runtime:
            is_app_or_game = parts[0] in ("apps", "games")
            is_inc = any(rel.startswith(pref) for pref in incubating)
            is_etaf_app = is_app_or_game and not any(rel.startswith(pref) for pref in non_etaf_apps)
            violations.extend(
                check_runtime_ast(
                    rel,
                    text,
                    is_app_or_game=is_app_or_game,
                    is_etaf_app_or_game=is_etaf_app,
                    is_incubating=is_inc,
                )
            )
            is_pkg_entry = (
                (len(parts) == 4 and parts[0] == "core" and parts[1] == "packages")
                or (len(parts) == 3 and parts[0] in ("libs", "apps", "games"))
            )
            if is_pkg_entry:
                violations.extend(check_autoload_interactive(root, p))

    return violations, len(files)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workspace", default=".", help="Workspace root directory.")
    parser.add_argument("paths", nargs="*", help="Optional files or directories to check.")
    args = parser.parse_args(argv)
    violations, count = check_workspace(pathlib.Path(args.workspace), args.paths or None)
    if violations:
        for rel, line, msg in violations:
            print(f"{rel}:{line}: {msg}", file=sys.stderr)
        print(f"check-elisp-rules: {len(violations)} violation(s) across {count} file(s)", file=sys.stderr)
        return 1
    print(f"check-elisp-rules: OK ({count} file(s) scanned, 0 violations)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
