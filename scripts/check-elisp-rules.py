#!/usr/bin/env python3
"""Static AST linter for workspace Elisp engineering invariants.

Replaces unstructured prose rules with executable checks over Emacs Lisp source:
  1. lexical-binding: every maintained .el file declares `lexical-binding: t`.
  2. view-font-size: app/game views avoid `:font-size` except explicit
     `; font-size-allow:` document typography.
  3. app-open-mode-line: `(etaf-app-open ...)` explicitly passes `:mode-line`.
  4. display-capabilities: ETAF apps/games use `etaf-display-capabilities`
     instead of bare `(display-graphic-p)`.
  5. no-emulation-keymap: apps/games do not touch `emulation-mode-map-alists`.
  6. no-cg-in-keys: `:keys` declarations never bind `"C-g"`.
  7. face-attribute-4arg: reject `(face-attribute FACE ATTR nil FRAME)` arg-order bug.
  8. cl-defstruct-generic-slot: reject `(:conc-name nil)` structs claiming
     generic slot names (`keymap`, `map`, `state`, ...).
  9. match-data-clobber: lambda REP in `replace-regexp-in-string` AND match-data
     readers (`match-string`/`match-beginning`/`match-end`/`replace-match`)
     never run after unguarded match-data clobberers (`split-string`, `string-trim*`,
     etc.) outside `save-match-data`.
 10. call-process-stderr-buffer: `(call-process ... (list OUT STDERR))` never passes
     `t` or a buffer symbol as STDERR (Emacs expects a filename or nil).
 11. encode-coding-nocopy: reject `(encode-coding-string STR CODING t)` mixing
     unibyte/multibyte strings across dynamic module boundaries.
 12. native-event-sync-prompt: `:on-native-event` handlers never invoke blocking
     minibuffer prompts outside a deferred timer.
 13. no-fullwidth-space-indent: view strings never use U+3000 fullwidth spaces.
 14. emacs29-string-pixel-width-2arg: reject 2-arg `(string-pixel-width STR BUF)`
     outside `ebox-measure.el` (Emacs 30+ only; breaks Emacs 29), and
     `emacs29-declare-important-return-value`: reject `(declare (important-return-value ...))`
     (Emacs 30+ only; emits unknown-property warnings on Emacs 29).
 15. autoload-interactive-mismatch: explicit `;;;###autoload (autoload 'SYM ... t)`
     cookies must match genuinely interactive definitions.
 16. docstring-width-80: runtime defun/defmacro docstrings stay <= 80 columns
     so `byte-compile-error-on-warn` passes cleanly.
 17. defcustom-no-mode-suffix: non-mode `defcustom` must never end in `-mode`.
 18. no-personal-path-leak: runtime source never embeds `~/.pi/`, `PI_CODING_AGENT_DIR`,
     `pi-skill`, or private hostnames (`vhkd.top`).
 19. no-silent-error-swallowing: shrink-only ratchet per file for `ignore-errors`,
     `with-demoted-errors`, and `(condition-case nil ... (error nil))` (0 on new files).
 20. size-and-nesting-ratchet: shrink-only ratchet per `lisp/*.el` file for code LOC
     (<= 800), max single def/component LOC (<= 100), and max S-exp depth (<= 16).
 21. view-purity-ratchet: `*-views.el` avoids process/file/timer/sqlite/create-image
     side effects (0 on new files; shrink-only ratchet on legacy files).
 22. intra-pkg-module-dag-ratchet: `lisp/*.el` avoids mutual require/declare-function
     cycles (0 on new packages; shrink-only ratchet on legacy packages).
 25. cli-service-callback-arity: `:on-success` and `:on-error` lambdas passed to
     `etaf-cli-service-call` must accept 1 argument.
 26. undefined-error-condition: `condition-case` handlers in full-workspace scans
     must reference real Emacs or workspace `define-error` condition symbols.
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
MATCH_SETTERS = frozenset({
    "string-match", "posix-string-match",
    "re-search-forward", "re-search-backward",
    "search-forward", "search-backward",
    "search-forward-regexp", "search-backward-regexp",
    "word-search-forward", "word-search-backward",
    "looking-at", "looking-back",
    "posix-search-forward", "posix-search-backward",
})
MATCH_READERS = frozenset({
    "match-string", "match-string-no-properties",
    "match-beginning", "match-end",
    "match-data", "replace-match", "match-substitute-replacement",
})
MATCH_DATA_STDLIB_CLOBBERERS = frozenset({
    "set-match-data",
    "split-string", "string-split", "split-string-and-unquote", "string-lines",
    "string-trim", "string-trim-left", "string-trim-right",
    "string-clean-whitespace", "org-trim",
    "url-unhex-string", "url-generic-parse-url",
    "format-spec", "xml-substitute-special",
})
MATCH_DATA_FLOW_CLOBBERERS = MATCH_DATA_STDLIB_CLOBBERERS | frozenset({
    "string-match-p", "string-replace", "replace-regexp-in-string",
})
MATCH_DATA_CLOBBERERS = MATCH_SETTERS | MATCH_DATA_FLOW_CLOBBERERS
BUILTIN_ERROR_CONDITIONS = frozenset({
    "error", "t", "quit", "user-error", "file-error", "file-missing",
    "file-already-exists", "file-locked", "permission-denied", "file-notify-error",
    "wrong-type-argument", "args-out-of-range", "void-function", "void-variable",
    "invalid-function", "wrong-number-of-arguments", "setting-constant",
    "invalid-read-syntax", "end-of-file", "json-error", "json-parse-error",
    "json-end-of-file", "json-trailing-content", "sqlite-error", "sqlite-locked-error",
    "dbus-error", "arith-error", "range-error", "domain-error", "overflow-error",
    "search-failed", "invalid-regexp", "buffer-read-only", "beginning-of-buffer",
    "end-of-buffer", "mark-inactive", "coding-system-error", "module-open-failed",
    "text-read-only", "cl-assertion-failed", "scan-error", "ftp-error", "url-http-error",
    "remote-file-error", "file-supersession", "invalid-operation", "process-error",
})
SYNC_MINIBUFFER_PROMPTS = frozenset({
    "y-or-n-p", "yes-or-no-p", "read-string", "read-passwd",
    "read-char-choice", "read-file-name", "completing-read",
})
DEFER_FORMS = frozenset({"run-at-time", "run-with-timer", "run-with-idle-timer"})

AUTOLOAD_COOKIE_RE = re.compile(
    r"^;;;###autoload\s+\(autoload\s+'([^\s()]+)\s+\"[^\"]+\"\s+\S+\s+(t|nil)\)",
    re.M,
)
DEFUN_LIKE_FORMS = frozenset({"defun", "cl-defun", "defmacro", "cl-defmacro", "defsubst"})
SIZE_CHECK_FORMS = DEFUN_LIKE_FORMS | frozenset({"etaf-define-component", "etaf-ui--define-component"})
VIEW_IMPURE_CALLS = frozenset({
    "make-process", "call-process", "start-process", "start-file-process",
    "insert-file-contents", "insert-file-contents-literally", "write-region",
    "run-at-time", "run-with-timer", "sqlite-open", "sqlite-select",
    "sqlite-execute", "etaf-db-select", "etaf-db-fts-search", "create-image",
})
PKG_EXTRA_PREFIXES: dict[str, tuple[str, ...]] = {
    "etaf-media": ("etaf-video-", "etaf-animated-", "etaf-pip-", "etaf-fullscreen-"),
}
PREFIX_DEF_FORMS = frozenset({
    "defun", "cl-defun", "defmacro", "cl-defmacro", "defsubst",
    "defvar", "defconst", "defcustom", "defvar-local",
    "define-minor-mode", "define-derived-mode",
    "etaf-define-component", "etaf-ui--define-component",
})
PERSONAL_LEAK_RE = re.compile(r"(?:~/\.pi/|PI_CODING_AGENT_DIR|\bpi-skill\b|vhkd\.top)")
BACKEND_LEAK_RE = re.compile(r"(?:~/\.pi/|PI_CODING_AGENT_DIR|\bpi-skill\b|vhkd\.top|127\.0\.0\.1:7890)")
BACKEND_SCAN_EXTS = frozenset({".mjs", ".js", ".py", ".sh"})
TRIVIAL_CONST_ATOMS = frozenset({"nil", "t", "0"})
DEFAULT_MAX_FILE_LOC = 800
DEFAULT_MAX_DEF_LOC = 100
DEFAULT_MAX_NESTING = 16
RATCHET_RELPATH = pathlib.Path("scripts/baselines/quality-ratchet.json")


def _load_ratchet(root: pathlib.Path) -> dict:
    p = root / RATCHET_RELPATH
    if not p.is_file():
        return {}
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _code_lines_count(text: str) -> int:
    count = 0
    for line in text.splitlines():
        s = line.strip()
        if s and not s.startswith(";"):
            count += 1
    return count


def _max_sexp_depth(node, depth: int = 1) -> int:
    if not isinstance(node, SexpList):
        return depth
    best = depth
    for child in node.items:
        if isinstance(child, SexpList):
            d = _max_sexp_depth(child, depth + 1)
            if d > best:
                best = d
    return best


def _node_end_line(node) -> int:
    if isinstance(node, Atom):
        return node.line + (node.value.count("\n") if node.kind == "str" else 0)
    if isinstance(node, SexpList):
        best = node.line
        for child in node.items:
            end = _node_end_line(child)
            if end > best:
                best = end
        return best
    return 0


def _is_trivial_constant(node) -> bool:
    if isinstance(node, Atom):
        if node.kind == "str" and node.value == '""':
            return True
        if node.value in TRIVIAL_CONST_ATOMS:
            return True
        return False
    if isinstance(node, SexpList) and node.kind == "quote" and len(node.items) == 2:
        inner = node.items[1]
        return atom_name(inner) == "nil" or (isinstance(inner, SexpList) and not inner.items)
    return False


def _is_silent_handler(handler: SexpList) -> bool:
    """Return True if a condition-case (error/t ...) handler silently swallows errors."""
    if not isinstance(handler, SexpList) or len(handler.items) < 2:
        return False
    if atom_name(handler.items[0]) not in ("error", "t"):
        return False
    body = handler.items[1:]
    if len(body) == 1 and _is_trivial_constant(body[0]):
        return True
    # Also catch (error (ignore err) nil) or (error (display-warning ... :debug) nil)
    if len(body) == 2 and _is_trivial_constant(body[1]) and isinstance(body[0], SexpList) and body[0].items:
        h0 = atom_name(body[0].items[0])
        if h0 == "ignore":
            return True
        if h0 == "display-warning" and any(atom_name(it) == ":debug" for it in body[0].items[1:]):
            return True
    return False


def _collect_file_quality_metrics(rel: str, text: str, forms: list) -> dict:
    """Measure error-swallowers, size, max def LOC, nesting depth, and view impurities."""
    swallowers = 0
    view_impure = 0
    is_views_file = bool(
        re.search(r"-views?(?:-[^/]+)?\.el$", rel) or "/views/" in rel
    )

    def scan(node, in_view_body: bool = False):
        nonlocal swallowers, view_impure
        if not isinstance(node, SexpList) or not node.items:
            return
        head = atom_name(node.items[0])
        if head in ("ignore-errors", "with-demoted-errors"):
            swallowers += 1
        elif head == "condition-case" and len(node.items) >= 4:
            for handler in node.items[3:]:
                if _is_silent_handler(handler):
                    swallowers += 1
        # Check view-body impurity lexically across ALL runtime files (skipping
        # deferred lambda callbacks like :on-click / :on-native-event), while also
        # keeping the legacy whole-file check on *-views.el / /views/ files.
        if (in_view_body or (rel.endswith("-views.el") or "/views/" in rel)) and head in VIEW_IMPURE_CALLS:
            view_impure += 1
        if head == "etaf-view":
            for child in node.items[1:]:
                scan(child, in_view_body=True)
            return
        if head == "etaf-define-component":
            i = 1
            while i < len(node.items):
                kw = atom_name(node.items[i])
                if kw in (":view", ":render") and i + 1 < len(node.items):
                    scan(node.items[i + 1], in_view_body=True)
                    i += 2
                else:
                    scan(node.items[i], in_view_body=False)
                    i += 1
            return
        if head == "lambda":
            # Lambdas are callbacks (event handlers, timers), not synchronous render calls.
            for child in node.items[1:]:
                scan(child, in_view_body=False)
            return
        for child in node.items[1:]:
            scan(child, in_view_body=in_view_body)

    max_def_loc = 0
    max_depth = 0
    lines = text.splitlines()
    for form in forms:
        scan(form, in_view_body=False)
        d = _max_sexp_depth(form)
        if d > max_depth:
            max_depth = d
        if isinstance(form, SexpList) and len(form.items) >= 3 and atom_name(form.items[0]) in SIZE_CHECK_FORMS:
            start = form.line
            end = _node_end_line(form)
            span_lines = lines[max(0, start - 1):min(len(lines), end)]
            code_span = sum(1 for ln in span_lines if ln.strip() and not ln.strip().startswith(";"))
            if code_span > max_def_loc:
                max_def_loc = code_span

    return {
        "file_loc": _code_lines_count(text),
        "max_def_loc": max_def_loc,
        "max_depth": max_depth,
        "swallowers": swallowers,
        "view_impure": view_impure,
    }


def _tarjan_sccs(edges: dict[str, set[str]]) -> list[list[str]]:
    """Compute strongly connected components via Tarjan's algorithm."""
    index = 0
    stack: list[str] = []
    on_stack: set[str] = set()
    indices: dict[str, int] = {}
    lowlink: dict[str, int] = {}
    sccs: list[list[str]] = []

    def strongconnect(v: str) -> None:
        nonlocal index
        indices[v] = index
        lowlink[v] = index
        index += 1
        stack.append(v)
        on_stack.add(v)
        for w in sorted(edges.get(v, ())):
            if w not in indices:
                strongconnect(w)
                if lowlink[w] < lowlink[v]:
                    lowlink[v] = lowlink[w]
            elif w in on_stack:
                if indices[w] < lowlink[v]:
                    lowlink[v] = indices[w]
        if lowlink[v] == indices[v]:
            comp: list[str] = []
            while True:
                w = stack.pop()
                on_stack.remove(w)
                comp.append(w)
                if w == v:
                    break
            sccs.append(comp)

    for v in sorted(edges):
        if v not in indices:
            strongconnect(v)
    return sccs


def _collect_pkg_cycles(root: pathlib.Path,
                        target_pkg_rels: set[str] | None = None) -> dict[str, int]:
    """Return {pkg_relpath: cyclic_node_count} via Tarjan SCC across lisp/*.el."""
    import workspace_layout
    req_re = re.compile(r"\(require\s+'([^\s()]+)")
    decl_re = re.compile(r'\(declare-function\s+[^\s()]+\s+"([^"\\]+)"')
    out: dict[str, int] = {}
    for _name, pkg_dir in sorted(workspace_layout.package_dirs(root).items()):
        pkg_rel = pkg_dir.relative_to(root).as_posix()
        if target_pkg_rels is not None and pkg_rel not in target_pkg_rels:
            continue
        lisp_dir = pkg_dir / "lisp"
        if not lisp_dir.is_dir():
            continue
        files = {f.stem: f for f in lisp_dir.glob("*.el")}
        edges = {k: set() for k in files}
        for stem, f in files.items():
            t = f.read_text(encoding="utf-8", errors="replace")
            for m in req_re.finditer(t):
                if m.group(1) in files and m.group(1) != stem:
                    edges[stem].add(m.group(1))
            for m in decl_re.finditer(t):
                target = pathlib.Path(m.group(1)).stem
                if target in files and target != stem:
                    edges[stem].add(target)
        sccs = _tarjan_sccs(edges)
        cyclic_nodes = sum(len(comp) for comp in sccs if len(comp) >= 2)
        if cyclic_nodes:
            out[pkg_dir.relative_to(root).as_posix()] = cyclic_nodes
    return out


def _collect_backend_leaks(root: pathlib.Path) -> dict[str, int]:
    """Return {rel_path: leak_count} for personal paths/proxy leaks in backends/."""
    out: dict[str, int] = {}
    for layer in ("core/packages", "apps", "games", "devtools", "manual"):
        base = root / layer
        if not base.is_dir():
            continue
        for p in sorted(base.glob("*/backends/**/*")):
            if not p.is_file() or p.suffix not in BACKEND_SCAN_EXTS:
                continue
            if set(p.relative_to(root).parts) & SKIP_PARTS:
                continue
            text = p.read_text(encoding="utf-8", errors="replace")
            hits = sum(1 for ln in text.splitlines() if BACKEND_LEAK_RE.search(ln))
            if hits:
                out[p.relative_to(root).as_posix()] = hits
    return out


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


def _lambda_accepts_arity(lam: SexpList, n: int) -> bool:
    """Return True if `(lambda ARGS ...)` can be called with N arguments."""
    if not isinstance(lam, SexpList) or len(lam.items) < 2 or atom_name(lam.items[0]) != "lambda":
        return True
    arg_node = lam.items[1]
    if atom_name(arg_node) == "nil":
        return n == 0
    if not isinstance(arg_node, SexpList):
        return True
    lo = 0
    hi: int | None = 0
    mode = "req"
    for it in arg_node.items:
        nm = atom_name(it)
        if nm == "&optional":
            mode = "opt"
        elif nm in ("&rest", "&body", "&key"):
            hi = None
            break
        elif nm == "&aux":
            break
        elif mode == "req":
            lo += 1
            if hi is not None:
                hi += 1
        elif mode == "opt":
            if hi is not None:
                hi += 1
    return n >= lo and (hi is None or n <= hi)


def _norm_match_target(node) -> str:
    """Return canonical target string key for match-data setter/reader args."""
    if isinstance(node, SexpList) and node.items:
        head = atom_name(node.items[0])
        if head in ("downcase", "upcase") and len(node.items) == 2:
            return _norm_match_target(node.items[1])
        if (head == "or" and len(node.items) == 3
                and _is_string_atom(node.items[2])
                and _string_content(node.items[2]) == ""):
            return _norm_match_target(node.items[1])
        return "(" + " ".join(_norm_match_target(c) for c in node.items) + ")"
    if isinstance(node, Atom):
        return node.value
    return "?"


def _count_elisp_regexp_groups(node) -> int | None:
    """Count max capture group index in a literal Elisp regexp string atom."""
    if not _is_string_atom(node):
        return None
    s = _string_content(node)
    el: list[str] = []
    i = 0
    while i < len(s):
        if s[i] == "\\" and i + 1 < len(s):
            el.append(s[i + 1])
            i += 2
        else:
            el.append(s[i])
            i += 1
    pat = "".join(el)
    cnt = 0
    max_g = 0
    in_charset = False
    charset_start = 0
    j = 0
    while j < len(pat):
        c = pat[j]
        if in_charset:
            if c == "]" and j > charset_start + 1:
                in_charset = False
            j += 1
            continue
        if c == "[":
            in_charset = True
            charset_start = j + 1 if (j + 1 < len(pat) and pat[j + 1] == "^") else j
            j += 1
            continue
        if c == "\\" and j + 1 < len(pat):
            if pat[j + 1] == "(":
                if pat[j + 2:j + 4] == "?:":
                    j += 4
                    continue
                m = re.match(r"\?([0-9]+):", pat[j + 2:])
                if m:
                    g = int(m.group(1))
                    if g > max_g:
                        max_g = g
                    if g > cnt:
                        cnt = g
                    j += 2 + m.end()
                    continue
                cnt += 1
                if cnt > max_g:
                    max_g = cnt
            j += 2
            continue
        j += 1
    return max_g


def _check_match_data_flow(forms: list, lines: list[str], add) -> None:
    """Detect match-data readers executed after clobberers without save-match-data."""
    seen: set[tuple[int, str, int, str]] = set()

    def clobber(st, line: int, fn: str):
        if st is None:
            return None
        if st[0] == "matched":
            return ("clobbered", st[1], line, fn)
        return st

    def merge(s1, s2):
        if s1 == s2:
            return s1
        if s1 is None:
            return s2
        if s2 is None:
            return s1
        if s1[0] == "clobbered":
            return s1
        if s2[0] == "clobbered":
            return s2
        return s1

    def eval_seq(items, st):
        cur = st
        for it in items:
            cur = ev(it, cur)
        return cur

    def eval_bindings(bnode, st, allow_single: bool = False):
        if not isinstance(bnode, SexpList):
            return st
        cur = st
        for b in bnode.items:
            if isinstance(b, SexpList):
                if len(b.items) >= 2:
                    cur = ev(b.items[1], cur)
                elif allow_single and len(b.items) == 1:
                    cur = ev(b.items[0], cur)
        return cur

    def ev(node, st):
        if not isinstance(node, SexpList) or not node.items or node.kind == "quote":
            return st
        if node.kind == "vec":
            return eval_seq(node.items, st)
        head = atom_name(node.items[0])
        args = node.items[1:]
        if head in ("quote", "function", "declare", "interactive"):
            return st
        if head == "lambda":
            eval_seq(args[1:], None)
            return st
        if head in DEFUN_LIKE_FORMS:
            eval_seq(args[2:], None)
            return None
        if head == "save-match-data":
            eval_seq(args, st)
            return st
        if head == "replace-regexp-in-string":
            cur = st
            for idx, arg in enumerate(args):
                if idx == 1 and isinstance(arg, SexpList) and arg.items and atom_name(arg.items[0]) == "lambda":
                    eval_seq(arg.items[2:], ("matched", arg.line, None, None, None))
                else:
                    cur = ev(arg, cur)
            return clobber(cur, node.line, head)
        if head in ("let", "let*"):
            return eval_seq(args[1:], eval_bindings(args[0], st, False)) if args else st
        if head in ("when-let", "when-let*", "if-let", "if-let*", "and-let*"):
            if not args:
                return st
            cur = eval_bindings(args[0], st, True)
            if head.startswith(("when", "and")):
                return merge(cur, eval_seq(args[1:], cur))
            ts = ev(args[1], cur) if len(args) >= 2 else cur
            es = eval_seq(args[2:], st) if len(args) >= 3 else st
            return merge(ts, es)
        if head == "if" and args:
            cs = ev(args[0], st)
            ts = ev(args[1], cs) if len(args) >= 2 else cs
            ein = st if (cs and cs[0] == "matched" and (st is None or st[1] != cs[1])) else cs
            es = eval_seq(args[2:], ein) if len(args) >= 3 else ein
            return merge(ts, es)
        if head == "when" and args:
            cs = ev(args[0], st)
            bs = eval_seq(args[1:], cs)
            return merge(st if (cs and cs[0] == "matched" and st is None) else cs, bs)
        if head == "unless" and args:
            cs = ev(args[0], st)
            ein = st if (cs and cs[0] == "matched" and (st is None or st[1] != cs[1])) else cs
            return merge(cs, eval_seq(args[1:], ein))
        if head == "cond":
            cur_t = st
            res = None
            for cl in args:
                if isinstance(cl, SexpList) and cl.items:
                    ts = ev(cl.items[0], cur_t)
                    bs = eval_seq(cl.items[1:], ts)
                    res = merge(res, bs)
                    if ts and ts[0] in ("clobbered", "matched"):
                        cur_t = ts
            return res
        if head == "while" and args:
            cs = ev(args[0], st)
            bs = eval_seq(args[1:], cs)
            cs2 = ev(args[0], bs)
            if cs2 != cs:
                eval_seq(args[1:], cs2)
            return merge(st, bs)
        if head in ("dolist", "dotimes") and args:
            cur = ev(args[0].items[1], st) if (isinstance(args[0], SexpList) and len(args[0].items) >= 2) else st
            s1 = eval_seq(args[1:], cur)
            s2 = eval_seq(args[1:], s1)
            return merge(cur, s2)
        if head == "setq":
            cur = st
            for i in range(1, len(args), 2):
                cur = ev(args[i], cur)
            return cur
        if head == "or":
            cur = st
            res = None
            for a in args:
                as_ = ev(a, cur)
                res = merge(res, as_)
                if as_ and as_[0] == "clobbered":
                    cur = as_
            return res
        if head == "condition-case" and len(args) >= 2:
            res = ev(args[1], st)
            for h in args[2:]:
                if isinstance(h, SexpList) and len(h.items) >= 2:
                    res = merge(res, eval_seq(h.items[1:], st))
            return res
        if head in ("pcase", "cl-case") and args:
            cur = ev(args[0], st)
            res = cur
            for cl in args[1:]:
                if isinstance(cl, SexpList) and len(cl.items) >= 2:
                    res = merge(res, eval_seq(cl.items[1:], cur))
            return res
        if head in ("pcase-let", "pcase-let*") and args:
            return eval_seq(args[1:], eval_bindings(args[0], st, False))

        cur = eval_seq(args, st)
        if head in MATCH_READERS:
            if cur is not None and cur[0] == "clobbered":
                key = (node.line, head, cur[2], cur[3])
                if key not in seen and not _has_inline_opt_out(lines, node.line, "match-data-allow:"):
                    seen.add(key)
                    add(node.line, "match-data-clobber",
                        f"`{head}` reads match-data clobbered by `{cur[3]}` on line {cur[2]}; capture match strings/offsets before calling `{cur[3]}` or wrap in `save-match-data`")
            elif cur is not None and cur[0] == "matched":
                reader_target = None
                if head in ("match-string", "match-string-no-properties"):
                    reader_target = _norm_match_target(args[1]) if len(args) >= 2 else "__buf__"
                elif head == "replace-match":
                    reader_target = _norm_match_target(args[3]) if len(args) >= 4 else "__buf__"
                setter_line, setter_target, max_groups, setter_fn = cur[1], cur[2], cur[3], cur[4]
                req_group = None
                if head in ("match-string", "match-string-no-properties", "match-beginning", "match-end") and args:
                    g_atom = atom_name(args[0])
                    if g_atom and g_atom.isdigit():
                        req_group = int(g_atom)
                mismatch = (
                    (reader_target is not None and setter_target is not None and reader_target != setter_target)
                    or (req_group is not None and max_groups is not None and req_group > max_groups)
                )
                if mismatch and setter_fn:
                    key = (node.line, head, setter_line, setter_fn)
                    if key not in seen and not _has_inline_opt_out(lines, node.line, "match-data-allow:"):
                        seen.add(key)
                        add(node.line, "match-data-clobber",
                            f"`{head}` reads match-data clobbered by `{setter_fn}` on line {setter_line}; capture match strings/offsets before calling `{setter_fn}` or wrap in `save-match-data`")
            return cur
        if head in MATCH_SETTERS:
            target = _norm_match_target(args[1]) if (head in ("string-match", "posix-string-match") and len(args) >= 2) else "__buf__"
            max_g = _count_elisp_regexp_groups(args[0]) if args else None
            return ("matched", node.line, target, max_g, head)
        if head in MATCH_DATA_FLOW_CLOBBERERS:
            return clobber(cur, node.line, head)
        return cur

    for form in forms:
        ev(form, None)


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
        if in_view and is_app_or_game:
            for item in node.items:
                if atom_name(item) == ":font-size":
                    if not _has_inline_opt_out(lines, item.line, "font-size-allow:"):
                        add(item.line, "view-font-size",
                            "avoid `:font-size` in app/game views; express hierarchy via color, weight, and spacing")

        # Rule 3: explicit :mode-line in etaf-app-open.
        if head == "etaf-app-open" and is_app_or_game:
            keys = {atom_name(it) for it in node.items[1:] if atom_name(it) and atom_name(it).startswith(":")}
            if ":mode-line" not in keys:
                add(node.line, "app-open-mode-line",
                    "`etaf-app-open` must pass `:mode-line t` (or explicit `:mode-line nil` for frameless overlays)")

        # Rule 4: no bare (display-graphic-p) in ETAF apps/games.
        if head == "display-graphic-p" and is_etaf_app_or_game:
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

        # Rule 14: 2-arg (string-pixel-width STR BUF) and (declare (important-return-value ...)) are Emacs 30+ only.
        if head == "string-pixel-width" and len(node.items) >= 3:
            if rel != "core/packages/ebox/lisp/ebox-measure.el" and not _has_inline_opt_out(lines, node.line, "string-pixel-width-allow:"):
                add(node.line, "emacs29-string-pixel-width-2arg",
                    "2-arg `(string-pixel-width STR BUF)` fails on Emacs 29; probe arity or use `ebox`/single-arg fallback")
        if head == "declare":
            for spec in node.items[1:]:
                if isinstance(spec, SexpList) and spec.items and atom_name(spec.items[0]) == "important-return-value":
                    add(spec.line, "emacs29-declare-important-return-value",
                        "`(declare (important-return-value ...))` warns on Emacs 29; use `(side-effect-free t)` on pure functions or omit")

        # Rule 25: etaf-cli-service-call :on-success / :on-error lambdas receive 1 arg.
        if head == "etaf-cli-service-call":
            i = 1
            while i + 1 < len(node.items):
                kw = atom_name(node.items[i])
                if kw in (":on-success", ":on-error"):
                    cb = node.items[i + 1]
                    if isinstance(cb, SexpList) and cb.items and atom_name(cb.items[0]) == "lambda":
                        if not _lambda_accepts_arity(cb, 1):
                            add(cb.line, "cli-service-callback-arity",
                                f"`etaf-cli-service-call` `{kw}` lambda must accept 1 argument")
                    i += 2
                else:
                    i += 1

        if head == "expr" and in_view:
            for child in node.items[1:]:
                walk(child, in_view=False)
            return

        for child in node.items:
            walk(child, in_view=in_view)

    # Rule 16: docstring width <= 80 columns on runtime definitions.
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

    # Rule 17: non-mode `defcustom` must never end in `-mode`.
    for form in forms:
        if (isinstance(form, SexpList) and len(form.items) >= 3
                and atom_name(form.items[0]) == "defcustom"):
            cname = atom_name(form.items[1])
            if cname and cname.endswith("-mode"):
                add(form.line, "defcustom-no-mode-suffix",
                    f"`defcustom` `{cname}` ends in `-mode` (reserved for major/minor modes); rename to `-style`/`-layout`")

    # Rule 18: no author-personal paths or private domain leaks in runtime source.
    for idx, line in enumerate(lines, 1):
        m = PERSONAL_LEAK_RE.search(line)
        if m:
            add(idx, "no-personal-path-leak",
                f"runtime source contains personal/private path token `{m.group(0)}`")

    # Rule 23 (G-19): zero ;;;###autoload startup load-path pollution.
    for m in re.finditer(r"^;;;###autoload\s*\n\s*\(eval-and-compile\b", text, re.M):
        line_no = text[:m.start()].count("\n") + 1
        add(line_no, "no-autoload-load-path-pollution",
            "never tag `(eval-and-compile ... load-path ...)` with `;;;###autoload`; keep it load-time only")

    # Rule 24 (G-13): single-package single-prefix namespace ownership across all packages.
    parts = pathlib.PurePosixPath(rel).parts
    pkg_name = None
    if len(parts) >= 4 and parts[0] == "core" and parts[1] == "packages":
        pkg_name = parts[2]
    elif len(parts) >= 3 and parts[0] in ("apps", "games", "devtools", "manual", "libs"):
        pkg_name = parts[1]
    if pkg_name:
        prefix = pkg_name + "-"
        extra_prefixes = PKG_EXTRA_PREFIXES.get(pkg_name, ())
        allowed_prefixes = (prefix,) + extra_prefixes
        allowed_exact = {pkg_name} | {ep.rstrip("-") for ep in extra_prefixes}
        for form in forms:
            if (isinstance(form, SexpList) and len(form.items) >= 2
                    and atom_name(form.items[0]) in PREFIX_DEF_FORMS):
                if atom_name(form.items[0]) == "defvar" and len(form.items) == 2:
                    continue
                sym = atom_name(form.items[1])
                if sym and not (sym in allowed_exact or sym.startswith(allowed_prefixes)):
                    add(form.line, "single-package-prefix",
                        f"symbol `{sym}` in package `{pkg_name}` must use `{prefix}` prefix (G-13)")

    for form in forms:
        walk(form, in_view=False)

    # Rule 9b: flow-sensitive match-data clobbering across match readers.
    _check_match_data_flow(forms, lines, add)

    return violations


def check_autoload_interactive(root: pathlib.Path, entry: pathlib.Path) -> list[tuple[str, int, str]]:
    """Rule 15: explicit autoload interactive flag must match defun/cl-defun."""
    rel = entry.relative_to(root).as_posix()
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


def check_workspace(root: pathlib.Path, paths: list[str] | None = None, *,
                    write_ratchet: bool = False) -> tuple[list[tuple[str, int, str]], int]:
    root = root.resolve()
    incubating, non_etaf_apps = _load_workspace_meta(root)
    ratchet = _load_ratchet(root)
    ratchet_files = ratchet.get("files") if isinstance(ratchet.get("files"), dict) else {}
    ratchet_cycles = ratchet.get("pkg_cycles") if isinstance(ratchet.get("pkg_cycles"), dict) else {}
    ratchet_backend_leaks = ratchet.get("backend_leaks") if isinstance(ratchet.get("backend_leaks"), dict) else {}
    measured_files: dict[str, dict] = {}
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
            or (len(parts) >= 3 and parts[0] in ("devtools", "manual", "libs", "apps", "games") and (len(parts) == 3 or parts[2] == "lisp"))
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
                or (len(parts) == 3 and parts[0] in ("devtools", "manual", "libs", "apps", "games"))
            )
            if is_pkg_entry:
                violations.extend(check_autoload_interactive(root, p))

            # Rules 19-21: shrink-only ratchets when workspace has a baseline file.
            if ratchet or write_ratchet:
                forms = parse(tokenize(text))
                m = _collect_file_quality_metrics(rel, text, forms)
                is_lisp_mod = not is_pkg_entry
                if write_ratchet:
                    entry_rec = {}
                    if m["swallowers"] > 0:
                        entry_rec["swallowers"] = m["swallowers"]
                    if is_lisp_mod and m["file_loc"] > DEFAULT_MAX_FILE_LOC:
                        entry_rec["file_loc"] = m["file_loc"]
                    if m["max_def_loc"] > DEFAULT_MAX_DEF_LOC:
                        entry_rec["max_def_loc"] = m["max_def_loc"]
                    if m["max_depth"] > DEFAULT_MAX_NESTING:
                        entry_rec["max_depth"] = m["max_depth"]
                    if m["view_impure"] > 0:
                        entry_rec["view_impure"] = m["view_impure"]
                    if entry_rec:
                        measured_files[rel] = entry_rec
                else:
                    lim = ratchet_files.get(rel) or {}
                    max_swallow = lim.get("swallowers", 0)
                    if m["swallowers"] > max_swallow:
                        violations.append((
                            rel, 1,
                            f"[no-silent-error-swallowing] {m['swallowers']} ignore-errors/silent catch exceeds ratchet ceiling {max_swallow}",
                        ))
                    max_floc = lim.get("file_loc", DEFAULT_MAX_FILE_LOC)
                    if is_lisp_mod and m["file_loc"] > max_floc:
                        violations.append((
                            rel, 1,
                            f"[size-and-nesting-ratchet] file code LOC {m['file_loc']} exceeds ceiling {max_floc}; split module instead of growing it",
                        ))
                    max_dloc = lim.get("max_def_loc", DEFAULT_MAX_DEF_LOC)
                    if m["max_def_loc"] > max_dloc:
                        violations.append((
                            rel, 1,
                            f"[size-and-nesting-ratchet] max def/component LOC {m['max_def_loc']} exceeds ceiling {max_dloc}; decompose helper functions",
                        ))
                    max_dep = lim.get("max_depth", DEFAULT_MAX_NESTING)
                    if m["max_depth"] > max_dep:
                        violations.append((
                            rel, 1,
                            f"[size-and-nesting-ratchet] max S-exp nesting depth {m['max_depth']} exceeds ceiling {max_dep}",
                        ))
                    max_vi = lim.get("view_impure", 0)
                    if m["view_impure"] > max_vi:
                        violations.append((
                            rel, 1,
                            f"[view-purity-ratchet] {m['view_impure']} impure side-effect call(s) in view file exceeds ceiling {max_vi}",
                        ))

    # Rule 26: undefined condition-case error symbols across full workspace.
    if not paths:
        defined_errors = set(BUILTIN_ERROR_CONDITIONS)
        runtime_parsed: list[tuple[str, list]] = []
        for p in files:
            rel = p.relative_to(root).as_posix()
            text = p.read_text(encoding="utf-8", errors="replace")
            for m in re.finditer(r"\(define-error\s+'([^\s()\"']+)", text):
                defined_errors.add(m.group(1))
            parts = pathlib.PurePosixPath(rel).parts
            is_rt = (
                (len(parts) >= 4 and parts[0] == "core" and parts[1] == "packages" and (len(parts) == 4 or parts[3] == "lisp"))
                or (len(parts) >= 3 and parts[0] in ("devtools", "manual", "libs", "apps", "games") and (len(parts) == 3 or parts[2] == "lisp"))
            )
            if is_rt:
                runtime_parsed.append((rel, parse(tokenize(text))))

        def _check_cc_syms(node, rel_path: str) -> None:
            if not isinstance(node, SexpList) or not node.items or node.kind == "quote":
                return
            if atom_name(node.items[0]) == "condition-case" and len(node.items) >= 4:
                for h in node.items[3:]:
                    if isinstance(h, SexpList) and h.items:
                        cond = h.items[0]
                        syms = ([cond.value] if isinstance(cond, Atom)
                                else [atom_name(x) for x in cond.items] if isinstance(cond, SexpList)
                                else [])
                        for sym in syms:
                            if sym and sym not in defined_errors:
                                violations.append((
                                    rel_path, h.line,
                                    f"[undefined-error-condition] `condition-case` catches undefined error symbol `{sym}`",
                                ))
            for ch in node.items[1:]:
                _check_cc_syms(ch, rel_path)

        for rel_path, pforms in runtime_parsed:
            for pf in pforms:
                _check_cc_syms(pf, rel_path)

    # Rule 22 (Tarjan SCC) & Rule 18 (backends/ personal leaks).
    if not paths and (ratchet or write_ratchet):
        cycles = _collect_pkg_cycles(root)
        backend_leaks = _collect_backend_leaks(root)
        if write_ratchet:
            out_path = root / RATCHET_RELPATH
            out_path.parent.mkdir(parents=True, exist_ok=True)
            out_path.write_text(
                json.dumps(
                    {
                        "schema": 2,
                        "defaults": {
                            "file_loc": DEFAULT_MAX_FILE_LOC,
                            "max_def_loc": DEFAULT_MAX_DEF_LOC,
                            "max_depth": DEFAULT_MAX_NESTING,
                            "swallowers": 0,
                            "view_impure": 0,
                            "pkg_cycles": 0,
                            "backend_leaks": 0,
                        },
                        "files": dict(sorted(measured_files.items())),
                        "pkg_cycles": dict(sorted(cycles.items())),
                        "backend_leaks": dict(sorted(backend_leaks.items())),
                    },
                    indent=2,
                    sort_keys=True,
                ) + "\n",
                encoding="utf-8",
            )
        else:
            for pkg_rel, count in sorted(cycles.items()):
                lim = ratchet_cycles.get(pkg_rel, 0)
                if count > lim:
                    violations.append((
                        pkg_rel, 1,
                        f"[intra-pkg-module-dag-ratchet] {count} lisp/ module(s) trapped in Tarjan SCC cycle(s) exceeds ceiling {lim}",
                    ))
            for b_rel, count in sorted(backend_leaks.items()):
                lim = ratchet_backend_leaks.get(b_rel, 0)
                if count > lim:
                    violations.append((
                        b_rel, 1,
                        f"[no-personal-path-leak] {count} personal/private path or local proxy leak(s) in backend exceeds ceiling {lim}",
                    ))
    elif paths and ratchet and not write_ratchet:
        import workspace_layout
        resolved_targets = [
            (pathlib.Path(raw) if pathlib.Path(raw).is_absolute() else (root / raw)).resolve()
            for raw in paths
        ]
        touched_pkgs: set[str] = set()
        for _name, pkg_dir in workspace_layout.package_dirs(root).items():
            pkg_res = pkg_dir.resolve()
            if any(tp == pkg_res or pkg_res in tp.parents or tp in pkg_res.parents
                   for tp in resolved_targets):
                touched_pkgs.add(pkg_dir.relative_to(root).as_posix())
        if touched_pkgs:
            for pkg_rel, count in sorted(_collect_pkg_cycles(root, touched_pkgs).items()):
                lim = ratchet_cycles.get(pkg_rel, 0)
                if count > lim:
                    violations.append((
                        pkg_rel, 1,
                        f"[intra-pkg-module-dag-ratchet] {count} lisp/ module(s) trapped in Tarjan SCC cycle(s) exceeds ceiling {lim}",
                    ))

    return violations, len(files)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workspace", default=".", help="Workspace root directory.")
    parser.add_argument("--write-ratchet", action="store_true",
                        help="Record or shrink scripts/baselines/quality-ratchet.json from current metrics.")
    parser.add_argument("paths", nargs="*", help="Optional files or directories to check.")
    args = parser.parse_args(argv)
    violations, count = check_workspace(
        pathlib.Path(args.workspace), args.paths or None, write_ratchet=args.write_ratchet
    )
    if violations:
        for rel, line, msg in violations:
            print(f"{rel}:{line}: {msg}", file=sys.stderr)
        print(f"check-elisp-rules: {len(violations)} violation(s) across {count} file(s)", file=sys.stderr)
        return 1
    print(f"check-elisp-rules: OK ({count} file(s) scanned, 0 violations)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
