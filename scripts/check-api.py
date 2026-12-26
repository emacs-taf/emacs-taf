#!/usr/bin/env python3
"""Check root Commentary API declarations and cross-package Lisp references."""
import argparse
import json
from pathlib import Path
import re
import sys
import subprocess

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import elisp_sexp
import workspace_layout

API = re.compile(r'^;; (Function|Macro|Variable|Hook|Error|Component): ([^\s()]+)(.*)$', re.M)
REQUIRES = re.compile(r'^;; Package-Requires: (.+)$', re.M)
REQUIREMENT = re.compile(r'\(([a-z][a-z0-9-]*) "[0-9]+(?:\.[0-9]+)*"\)')
DEFINITION = re.compile(r"(?<!['`])\((?:defun|cl-defun|defmacro|cl-defmacro|defsubst|defvar|defconst|defcustom|defvar-local|define-minor-mode|define-derived-mode|etaf-ui--define-component|etaf-define-component)\s+([^\s()]+)")


def tokens(source):
    """Keep Lisp symbols/references, excluding comments, strings and characters."""
    return elisp_sexp.symbol_tokens(source)


def declarations(entry):
    source = entry.read_text()
    if ';;; Commentary:' not in source or ';;; Code:' not in source:
        return {}, [f'{entry}: missing Commentary/Code sections']
    commentary = source.split(';;; Commentary:', 1)[1].split(';;; Code:', 1)[0]
    records = {}; errors = []; bindings = set()
    matches = list(API.finditer(commentary))
    for index, match in enumerate(matches):
        kind, name, signature = match.groups()
        detail = commentary[match.end():matches[index+1].start() if index+1<len(matches) else len(commentary)]
        namespace = {'Function': 'function', 'Macro': 'function',
                     'Variable': 'value', 'Hook': 'value',
                     'Error': 'error', 'Component': 'component'}[kind]
        binding = (namespace, name)
        if binding in bindings:
            errors.append(f'{entry}: duplicate API declaration: {name} ({namespace})')
        bindings.add(binding)
        if '--' in name: errors.append(f'{entry}: private symbol declared as API: {name}')
        if kind in ('Function', 'Macro', 'Component') and not signature.strip().startswith('('):
            errors.append(f'{entry}: {name} needs a calling signature')
        if not re.search(r'^;;\s+\S', detail, re.M): errors.append(f'{entry}: {name} needs usage/behavior documentation')
        records.setdefault(name, set()).add(kind.lower())
    if not records: errors.append(f'{entry}: public API declarations are empty')
    return records, errors


def struct_symbols(source):
    """Recognize cl-defstruct accessors, constructors, predicates and copiers.

    This intentionally recognizes literal definitions; dynamically generated
    symbols remain a review concern.
    """
    result = set()

    def walk(node):
        if not isinstance(node, elisp_sexp.SexpList):
            return
        if node.kind == 'list' and len(node.items) >= 2 and elisp_sexp.is_symbol(node.items[0], 'cl-defstruct'):
            header = node.items[1]
            if elisp_sexp.is_list(header) and header.items:
                name = elisp_sexp.atom_name(header.items[0]) if elisp_sexp.is_symbol(header.items[0]) else None
                options = header.items[1:]
            elif elisp_sexp.is_symbol(header):
                name = header.value
                options = []
            else:
                name = None
                options = []
            if name and not name.startswith(','):
                prefix = name + '-'
                constructors = []
                predicate = name + '-p'
                copier = 'copy-' + name
                for option in options:
                    if not (elisp_sexp.is_list(option) and len(option.items) >= 2):
                        continue
                    key = elisp_sexp.atom_name(option.items[0])
                    val = elisp_sexp.atom_name(option.items[1])
                    if not key or not val:
                        continue
                    if key == ':conc-name':
                        prefix = '' if val == 'nil' else val
                    elif key == ':constructor':
                        constructors.append(val)
                    elif key == ':predicate':
                        predicate = val
                    elif key == ':copier':
                        copier = val
                result.update(x for x in [predicate, copier] + (constructors or ['make-' + name]) if x != 'nil')
                for slot in node.items[2:]:
                    if elisp_sexp.is_list(slot) and slot.items:
                        slot_name = elisp_sexp.atom_name(slot.items[0]) if elisp_sexp.is_symbol(slot.items[0]) else None
                    elif elisp_sexp.is_symbol(slot):
                        slot_name = slot.value
                    else:
                        slot_name = None
                    if slot_name and not slot_name.startswith(':'):
                        result.add(prefix + slot_name)
        for sub in node.items:
            walk(sub)

    for form in elisp_sexp.parse(source):
        walk(form)
    return result


def _has_interactive_clause(body_items):
    """Return True if a function/lambda body starts with `(interactive ...)`."""
    idx = 0
    while idx < len(body_items):
        item = body_items[idx]
        if isinstance(item, elisp_sexp.Atom) and item.kind == 'str':
            idx += 1
        elif (elisp_sexp.is_list(item) and item.items
              and elisp_sexp.is_symbol(item.items[0], 'declare')):
            idx += 1
        else:
            break
    if idx < len(body_items):
        cand = body_items[idx]
        return (elisp_sexp.is_list(cand) and cand.items
                and elisp_sexp.is_symbol(cand.items[0], 'interactive'))
    return False


def _is_interactive_lambda(node):
    """Return True if NODE is `(lambda ... (interactive ...))` (optionally `#'`-quoted)."""
    if not node:
        return False
    if (isinstance(node, elisp_sexp.SexpList) and node.kind == 'quote'
            and len(node.items) == 2 and elisp_sexp.atom_name(node.items[0]) == "#'"):
        node = node.items[1]
    elif (elisp_sexp.is_list(node) and len(node.items) == 2
          and elisp_sexp.is_symbol(node.items[0], 'function')):
        node = node.items[1]
    if not elisp_sexp.is_list(node) or len(node.items) < 3:
        return False
    if elisp_sexp.is_symbol(node.items[0], 'lambda'):
        return _has_interactive_clause(node.items[2:])
    return False


_MODE_DEFINERS = (
    'define-derived-mode', 'define-minor-mode',
    'define-globalized-minor-mode', 'define-global-minor-mode',
    'define-generic-mode', 'define-compilation-mode',
    'easy-mmode-define-minor-mode',
)
_TRANSIENT_DEFINERS = (
    'transient-define-prefix', 'transient-define-suffix',
    'transient-define-infix', 'transient-define-argument',
)


def _mode_has_non_interactive_option(items):
    """Return True if mode-definer ITEMS explicitly declare `:interactive nil`."""
    idx = 2
    while idx < len(items):
        if elisp_sexp.is_symbol(items[idx], ':interactive'):
            if idx + 1 < len(items) and elisp_sexp.is_symbol(items[idx + 1], 'nil'):
                return True
            idx += 2
        else:
            idx += 1
    return False


def interactive_definitions(source):
    """Return list of (KIND, NAME) for interactive commands/modes at any executable depth."""
    results = []

    def walk(node):
        if not elisp_sexp.is_list(node) or not node.items:
            return
        items = node.items
        head = items[0].value if elisp_sexp.is_symbol(items[0]) else None
        if head in ('quote', 'function', 'defmacro', 'cl-defmacro', 'declare'):
            return
        if head in ('defun', 'cl-defun', 'defsubst', 'cl-defsubst'):
            if len(items) >= 4 and elisp_sexp.is_symbol(items[1]):
                if _has_interactive_clause(items[3:]):
                    results.append((head, items[1].value))
            for sub in items[3:]:
                walk(sub)
            return
        if head in _MODE_DEFINERS:
            if len(items) >= 2 and elisp_sexp.is_symbol(items[1]):
                if not _mode_has_non_interactive_option(items):
                    results.append((head, items[1].value))
            for sub in items[2:]:
                walk(sub)
            return
        if head == 'easy-menu-define':
            if len(items) >= 2 and elisp_sexp.is_symbol(items[1]) and items[1].value != 'nil':
                results.append((head, items[1].value))
            return
        if head in _TRANSIENT_DEFINERS:
            if len(items) >= 2 and elisp_sexp.is_symbol(items[1]):
                results.append((head, items[1].value))
            return
        if head == 'autoload':
            if len(items) >= 5:
                sym = elisp_sexp.quoted_symbol(items[1])
                if sym and not elisp_sexp.is_symbol(items[4], 'nil'):
                    results.append((head, sym))
            return
        if head in ('defalias', 'fset'):
            if len(items) >= 3:
                sym = elisp_sexp.quoted_symbol(items[1])
                if sym and _is_interactive_lambda(items[2]):
                    results.append((head, sym))
            return
        for sub in items[1:]:
            walk(sub)

    for form in elisp_sexp.parse(source):
        walk(form)
    return results


def private_autoload_cookies(source):
    """Return list of (KIND, NAME) for `;;;###autoload` cookies targeting private (`--') symbols."""
    results = []
    lines = source.splitlines(keepends=True)
    i, n = 0, len(lines)
    while i < n:
        stripped = lines[i].lstrip()
        if stripped.startswith(';;;###autoload'):
            tail = stripped[len(';;;###autoload'):].strip()
            snippet = tail if tail else ''.join(lines[i + 1:min(n, i + 12)])
            forms = elisp_sexp.parse(snippet)
            if forms and elisp_sexp.is_list(forms[0]) and len(forms[0].items) >= 2:
                items = forms[0].items
                head = items[0].value if elisp_sexp.is_symbol(items[0]) else None
                sym = None
                if head in ('autoload', 'defalias', 'fset'):
                    sym = elisp_sexp.quoted_symbol(items[1])
                elif head and elisp_sexp.is_symbol(items[1]):
                    sym = items[1].value
                if sym and '--' in sym:
                    results.append((head, sym))
        i += 1
    return results


def bare_autoload_non_interactive_modes(source):
    """Return list of (KIND, NAME) for bare `;;;###autoload` cookies on `:interactive nil` modes."""
    cookie_lines = []
    for idx, line in enumerate(source.splitlines()):
        stripped = line.lstrip()
        if stripped.startswith(';;;###autoload') and not stripped[len(';;;###autoload'):].strip():
            cookie_lines.append(idx + 1)
    if not cookie_lines:
        return []
    toks = elisp_sexp.tokenize(source)
    string_spans = [
        (tok.line, tok.line + tok.value.count('\n'))
        for tok in toks
        if tok.kind == 'str' and '\n' in tok.value
    ]
    real_cookie_lines = [
        ln for ln in cookie_lines
        if not any(start <= ln <= end for start, end in string_spans)
    ]
    if not real_cookie_lines:
        return []
    ordered_nodes = []

    def collect_nodes(node):
        if node is None:
            return
        ordered_nodes.append(node)
        if isinstance(node, elisp_sexp.SexpList):
            for sub in node.items:
                collect_nodes(sub)

    for form in elisp_sexp.parse(toks):
        collect_nodes(form)

    results = []
    seen_pos = set()
    pos = 0
    total = len(ordered_nodes)
    for cookie_line in real_cookie_lines:
        while pos < total and ordered_nodes[pos].line <= cookie_line:
            pos += 1
        if pos >= total or pos in seen_pos:
            continue
        seen_pos.add(pos)
        node = ordered_nodes[pos]
        if not elisp_sexp.is_list(node) or len(node.items) < 2:
            continue
        items = node.items
        head = items[0].value if elisp_sexp.is_symbol(items[0]) else None
        if (head in _MODE_DEFINERS
                and elisp_sexp.is_symbol(items[1])
                and _mode_has_non_interactive_option(items)):
            results.append((head, items[1].value))
    return results


def check_interactive_leaks(files, api_records, entry_name, *, check_undeclared=True):
    """Return errors for private (`--') or undeclared interactive commands/modes and invalid autoloads."""
    errors = []
    declared_functions = {sym for sym, kinds in api_records.items() if 'function' in kinds}
    pkg_stem = Path(entry_name).stem
    for path in files:
        source = path.read_text()
        for kind, name in interactive_definitions(source):
            if '--' in name:
                errors.append(
                    f'{path}: private interactive {kind} {name} leaks into M-x '
                    f'(make it non-interactive / pass :interactive nil / pass nil to easy-menu-define, '
                    f'and wrap keymap bindings in anonymous lambdas or uninterned make-symbol commands)'
                )
            elif check_undeclared and name not in declared_functions:
                errors.append(
                    f'{path}: undeclared interactive {kind} {name} leaks into M-x '
                    f'(either declare it as Function in {entry_name} Commentary or make it non-interactive; '
                    f'pass nil as symbol to easy-menu-define)'
                )
        for kind, name in private_autoload_cookies(source):
            errors.append(
                f'{path}: private {kind} {name} is marked ;;;###autoload '
                f'(remove ;;;###autoload from internal -- helpers)'
            )
        for kind, name in bare_autoload_non_interactive_modes(source):
            if '--' in name:
                continue
            errors.append(
                f'{path}: bare ;;;###autoload on :interactive nil {kind} {name}: '
                f'Emacs 29 loaddefs-gen ignores :interactive nil on mode definitions and emits an interactive autoload '
                f'(use explicit ;;;###autoload (autoload \'{name} "{pkg_stem}" nil nil) or remove ;;;###autoload)'
            )
    return errors


def _string_literal(node):
    """Return unquoted string content if NODE is a string literal, else None."""
    if not (isinstance(node, elisp_sexp.Atom) and node.kind == 'str' and len(node.value) >= 2):
        return None
    return re.sub(r'\\(.)', r'\1', node.value[1:-1])


def _entry_autoload_cookies(source, entry_stem):
    """Return sorted symbols registered by `;;;###autoload` targeting ENTRY_STEM."""
    targets = {entry_stem, f'{entry_stem}.el', f'{entry_stem}.elc'}
    found = set()

    def collect(node):
        if not elisp_sexp.is_list(node) or not node.items:
            return
        items = node.items
        head = items[0].value if elisp_sexp.is_symbol(items[0]) else None
        if head in ('quote', 'function', 'defun', 'cl-defun', 'defsubst',
                    'cl-defsubst', 'defmacro', 'cl-defmacro', 'declare', 'lambda'):
            return
        if head == 'autoload':
            if len(items) >= 3:
                sym = elisp_sexp.quoted_symbol(items[1])
                file_arg = _string_literal(items[2])
                if sym and file_arg in targets:
                    found.add(sym)
            return
        for sub in items[1:]:
            collect(sub)

    lines = source.splitlines(keepends=True)
    i, n = 0, len(lines)
    while i < n:
        stripped = lines[i].lstrip()
        if stripped.startswith(';;;###autoload'):
            tail = stripped[len(';;;###autoload'):].strip()
            snippet = tail if tail else ''.join(lines[i + 1:min(n, i + 20)])
            forms = elisp_sexp.parse(snippet)
            if forms:
                if tail:
                    for form in forms:
                        collect(form)
                else:
                    collect(forms[0])
        i += 1
    return sorted(found)


def _body_autoload_symbols(source):
    """Return sorted symbols registered by load-time `(autoload 'SYM ...)` forms."""
    found = set()

    def walk(node):
        if not elisp_sexp.is_list(node) or not node.items:
            return
        items = node.items
        head = items[0].value if elisp_sexp.is_symbol(items[0]) else None
        if head in ('quote', 'function', 'defun', 'cl-defun', 'defsubst',
                    'cl-defsubst', 'defmacro', 'cl-defmacro', 'declare', 'lambda'):
            return
        if head == 'autoload':
            if len(items) >= 3:
                sym = elisp_sexp.quoted_symbol(items[1])
                if sym:
                    found.add(sym)
            return
        for sub in items[1:]:
            walk(sub)

    for form in elisp_sexp.parse(source):
        walk(form)
    return sorted(found)


def check_chained_autoloads(entry):
    """Return errors for two-hop chained autoloads in a package root entry."""
    source = entry.read_text()
    cookie_syms = set(_entry_autoload_cookies(source, entry.stem))
    if not cookie_syms:
        return []
    body_syms = set(_body_autoload_symbols(source))
    errors = []
    for sym in sorted(cookie_syms & body_syms):
        errors.append(
            f'{entry}: chained autoload for {sym}: ;;;###autoload targets "{entry.stem}" '
            f'while the code body also contains (autoload \'{sym} ...); '
            f'Emacs call-interactively fails on two-hop chained autoloads at cold start '
            f'(Wrong type argument: symbolp, (autoload ...)). '
            f'Replace with a lazy-loading defun wrapper or a direct single-hop autoload.'
        )
    return errors


def package(root):
    entries = list(root.glob('*.el'))
    if len(entries) != 1: raise ValueError(f'{root}: expected one root entry')
    entry = entries[0]
    files = [entry] + sorted((root/'lisp').rglob('*.el'))
    example_roots = sorted(p for p in (root/'examples').glob('*')
                           if p.is_dir() and (p/(p.name+'.el')).is_file())
    examples = {p.name: package(p) for p in example_roots}
    diagnostic_files = [p for d in ('scripts', 'benchmarks', 'examples')
                        for p in (root/d).rglob('*.el')
                        if not any(p.is_relative_to(example) for example in example_roots)]
    example_files = [p for p in (root/'examples').rglob('*.el')
                     if not any(p.is_relative_to(example) for example in example_roots)]
    defined = set(); features = set()
    for p in files + diagnostic_files:
        text = p.read_text()
        text = re.sub(r'"(?:\\.|[^"\\])*"|;[^\n]*', lambda m: ' ' * len(m[0]), text)
        defined.update(sym for sym in DEFINITION.findall(text) if not sym.startswith(','))
        defined.difference_update(re.findall(r"\(defvar\s+([^\s()]+)\s*\)", text))
        defined.update(re.findall(r"\((?:define-error|defalias|defvaralias)\s+'([^\s()]+)", text))
        defined.update(struct_symbols(text))
        features.update(re.findall(r"\(provide\s+'([^\s()]+)", text))
    api, errors = declarations(entry)
    errors.extend(check_interactive_leaks(files, api, entry.name, check_undeclared=True))
    errors.extend(check_interactive_leaks(example_files, api, entry.name, check_undeclared=False))
    errors.extend(check_chained_autoloads(entry))
    return {'root':root, 'entry':entry, 'files':files, 'defined':defined, 'features':features,
            'api':api, 'errors':errors, 'examples':examples}


def required(entry):
    """Return the package names the entry's Package-Requires header names.

    None means the entry states no requirement at all, which leaves the
    declaration contract unenforced rather than guessed.
    """
    header = REQUIRES.search(entry.read_text())
    return REQUIREMENT.findall(header[1]) if header else None


def _runtime_provider_refs(source):
    """Return (hard_symbols, soft_symbols) referenced at runtime by SOURCE.

    Skips quoted data literals (`'foo`, `'(a b)`) so package catalogs or symbol
    tables do not trigger false Package-Requires omissions, while keeping
    unquoted calls, variable reads, `#'fn`, and hard `(require 'feat)`.
    """
    hard = set()
    soft = set()

    def walk(node):
        if isinstance(node, elisp_sexp.Atom):
            if elisp_sexp.is_symbol(node):
                hard.add(node.value)
            return
        if not isinstance(node, elisp_sexp.SexpList) or not node.items:
            return
        if node.kind == 'quote':
            q = elisp_sexp.atom_name(node.items[0])
            if q == "#'" and len(node.items) == 2:
                if elisp_sexp.is_symbol(node.items[1]):
                    hard.add(node.items[1].value)
                else:
                    walk(node.items[1])
            return
        head = elisp_sexp.atom_name(node.items[0])
        if head in ('quote', 'declare-function', 'defvar'):
            if head == 'declare-function' and len(node.items) >= 2 and elisp_sexp.is_symbol(node.items[1]):
                soft.add(node.items[1].value)
            elif head == 'defvar' and len(node.items) == 2 and elisp_sexp.is_symbol(node.items[1]):
                soft.add(node.items[1].value)
            elif head == 'defvar':
                for sub in node.items[2:]:
                    walk(sub)
            return
        if head == 'function' and len(node.items) == 2:
            if elisp_sexp.is_symbol(node.items[1]):
                hard.add(node.items[1].value)
            else:
                walk(node.items[1])
            return
        if head == 'require' and len(node.items) >= 2:
            feat = elisp_sexp.quoted_symbol(node.items[1])
            if feat:
                noerror = len(node.items) >= 4 and not elisp_sexp.is_symbol(node.items[3], 'nil')
                if noerror:
                    soft.add(feat)
                else:
                    hard.add(feat)
            return
        if head in ('fboundp', 'boundp', 'bound-and-true-p', 'featurep'):
            if len(node.items) >= 2:
                sym = (node.items[1].value if head == 'bound-and-true-p' and elisp_sexp.is_symbol(node.items[1])
                       else elisp_sexp.quoted_symbol(node.items[1]))
                if sym:
                    soft.add(sym)
            return
        if head == 'with-eval-after-load' and len(node.items) >= 2:
            feat = elisp_sexp.quoted_symbol(node.items[1])
            if feat:
                soft.add(feat)
            return
        for sub in node.items:
            walk(sub)

    for form in elisp_sexp.parse(source):
        walk(form)
    return hard - soft, soft


def check(packages, selected=None, known_providers=()):
    packages = dict(packages)
    selected = set(selected) if selected is not None else None
    pending = list(packages)
    while pending:
        parent = pending.pop()
        for name, example in packages[parent]['examples'].items():
            name = parent + '/examples/' + name
            packages[name] = example
            pending.append(name)
            if selected is not None and parent in selected:
                selected.add(name)
    errors = []
    owners = {}
    feature_owners = {}
    for name, pkg in packages.items():
        # Explicit exports cover generated accessors and macro-created components too.
        for sym in pkg['defined'] | set(pkg['api']):
            if sym in owners and owners[sym] != name:
                errors.append(f'{pkg["entry"]}: symbol {sym} is also owned by {owners[sym]}')
            owners[sym] = name
        for feature in pkg['features']: feature_owners[feature] = name
    for name, pkg in packages.items():
        if selected and name not in selected: continue
        errors.extend(pkg['errors'])
        tests = sorted(p for p in (pkg['root']/'tests').rglob('*.el') if 'fixtures' not in p.relative_to(pkg['root']).parts)
        example_roots = [example['root'] for example in pkg['examples'].values()]
        files = pkg['files'] + [p for p in sorted((pkg['root']/'examples').rglob('*.el'))
                               if not any(p.is_relative_to(root) for root in example_roots)] + tests
        unit_tests = {p for p in tests if 'unit' in p.relative_to(pkg['root']/'tests').parts}
        for file in files:
            is_unit = file in unit_tests
            source = file.read_text()
            for symbol in set(tokens(source)):
                provider = owners.get(symbol)
                if provider and symbol not in packages[provider]['api']:
                    if provider != name:
                        errors.append(f'{file}: {symbol} is internal to {provider}; use its root entry API')
                    elif file in tests and (not is_unit or '--' in symbol):
                        errors.append(f'{file}: {symbol} is internal to {provider}; use its root entry API')
            for literal in re.findall(r'\(intern(?:-soft)?\s+"([^"\\]+)"', source):
                provider = owners.get(literal)
                if provider and literal not in packages[provider]['api']:
                    if provider != name or (file in tests and (not is_unit or '--' in literal)):
                        errors.append(f'{file}: reflective reference to internal {provider} symbol {literal}')
            for library in re.findall(r'\((?:load|load-file)\s+"([^"\\]+)"', source):
                for provider, contract in packages.items():
                    if provider == name and (file not in tests or is_unit): continue
                    internal = contract['features'] - {contract['entry'].stem}
                    if Path(library).stem in internal:
                        errors.append(f'{file}: direct load of internal {provider} library {library}')
            for feature in re.findall(r"\(require\s+'([^\s()]+)", source):
                provider = feature_owners.get(feature)
                if provider and feature != packages[provider]['entry'].stem:
                    if provider != name or (file in tests and not is_unit):
                        errors.append(f'{file}: require {packages[provider]["entry"].stem}, not internal feature {feature}')
            uncommented = re.sub(r'("(?:\\.|[^"\\])*")|;[^\n]*', lambda m: m[1] or '', source)
            for library in re.findall(r'\(declare-function\s+[^\s()]+\s+"([^"\\]+)"', uncommented):
                lib = library[4:] if library.startswith('ext:') else library
                feat = Path(lib).stem
                provider = feature_owners.get(feat)
                if provider and feat != packages[provider]['entry'].stem:
                    if provider != name or (file in tests and not is_unit):
                        errors.append(f'{file}: declare-function from {packages[provider]["entry"].stem}, not internal library {library}')
        # A declared dependency names what the package itself consumes: the
        # archive resolves the closure, so a transitive provider stays out and a
        # declaration no source uses goes away.
        owner_of = {**feature_owners, **owners}
        declared = required(pkg['entry'])
        known = ({owner for owner in owner_of.values() if '/examples/' not in owner}
                 | set(known_providers))
        runtime, anywhere = set(), set()
        soft_providers = set()
        for file in pkg['files'] + files:
            text = file.read_text()
            consumed = set()
            for symbol in set(tokens(text)):
                provider = owner_of.get(symbol)
                if provider and provider != name and '/examples/' not in provider:
                    consumed.add(provider)
            anywhere.update(consumed)
            if file in pkg['files']:
                hard_syms, soft_syms = _runtime_provider_refs(text)
                for sym in soft_syms:
                    provider = owner_of.get(sym)
                    if provider and provider != name and '/examples/' not in provider:
                        soft_providers.add(provider)
                for sym in hard_syms:
                    provider = owner_of.get(sym)
                    if provider and provider != name and '/examples/' not in provider:
                        runtime.add(provider)
        runtime -= soft_providers
        if declared is not None:
            declared = set(declared) - {'emacs'}
            for missing in sorted(runtime - declared):
                errors.append(f'{pkg["entry"]}: Package-Requires omits {missing}, whose API its sources use')
            for unused in sorted((declared & known) - anywhere):
                errors.append(f'{pkg["entry"]}: Package-Requires declares {unused}, which no source uses')
    return sorted(set(errors))


def clone_provider(url, path):
    if url.startswith('git@'):
        host, location = url[4:].split(':', 1)
        url = 'https://' + host + '/' + location
    subprocess.run(['git','clone','--depth=1','--single-branch',url,str(path)],check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--workspace', type=Path)
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument('--providers-dir', type=Path)
    parser.add_argument('--fetch-providers', action='store_true')
    args = parser.parse_args()
    root = args.root.resolve()
    registry = json.loads((Path(__file__).parent/'api-workspace.json').read_text())
    if args.workspace:
        workspace = args.workspace.resolve()
        if args.fetch_providers:
            for name, entry in registry.items():
                if not workspace_layout.package_path(workspace, name).is_dir():
                    clone_provider(entry['url'], workspace / name)
        # Discover ALL packages across core/packages/, devtools/, manual/, apps/, games/
        # (no longer restricted to the legacy subset in api-workspace.json).
        discovered = workspace_layout.package_dirs(workspace)
        if not discovered:
            discovered = {
                p.name: p for p in sorted(workspace.iterdir())
                if p.is_dir() and not p.name.startswith('.')
            }
        packages = {
            name: package(pkg_dir)
            for name, pkg_dir in sorted(discovered.items())
            if (pkg_dir / (pkg_dir.name + '.el')).is_file()
        }
        selected = None
    else:
        own = package(root)
        name = next((n for n,e in registry.items() if e['entry']==own['entry'].stem), root.name)
        monorepo = workspace_layout.container_root(root)
        provider_dir = (args.providers_dir or (workspace_layout.core_packages_dir(monorepo) if monorepo else root.parent)).resolve()
        packages = {name: own}
        pending = [name]
        while pending:
            current = pending.pop()
            contract = packages[current]
            references = set()
            for file in contract['files'] + [p for d in ('examples', 'tests') for p in (contract['root']/d).rglob('*.el') if 'fixtures' not in p.relative_to(contract['root']).parts]:
                references.update(tokens(file.read_text()))
            dependencies = set()
            for symbol in references:
                provider = next((n for n,e in sorted(registry.items(), key=lambda pair:-len(pair[1]['entry']))
                                 if symbol==e['entry'] or symbol.startswith(e['entry']+'-')), None)
                if provider and provider not in packages: dependencies.add(provider)
            for dependency in sorted(dependencies):
                path = provider_dir / dependency
                if not path.is_dir() and monorepo is not None:
                    alt = workspace_layout.package_path(monorepo, dependency)
                    if alt.is_dir():
                        path = alt
                if args.fetch_providers and not path.exists():
                    clone_provider(registry[dependency]['url'], path)
                for nested in (path / 'core/packages' / dependency, path / 'packages' / dependency):
                    if nested.is_dir() and (nested / f'{dependency}.el').is_file():
                        path = nested
                        break
                if not path.is_dir():
                    parser.error(f'missing provider {dependency}; clone it beside this repository or use --fetch-providers --providers-dir PATH')
                packages[dependency] = package(path)
                pending.append(dependency)
        selected = {name}
    errors = check(packages, selected, registry)
    if args.workspace:
        # Also audit every package directory under workspace (including apps not
        # in api-workspace.json) plus root etaf-install.el for M-x leaks.
        for pkg_name, pkg_dir in sorted(discovered.items()):
            if pkg_name in packages:
                continue
            entry = pkg_dir / (pkg_dir.name + '.el')
            if not entry.is_file():
                continue
            pkg_api, pkg_errs = declarations(entry)
            errors.extend(pkg_errs)
            pkg_files = [entry] + sorted((pkg_dir / 'lisp').rglob('*.el'))
            ex_roots = [p for p in (pkg_dir / 'examples').glob('*')
                        if p.is_dir() and (p / (p.name + '.el')).is_file()]
            ex_files = [p for p in (pkg_dir / 'examples').rglob('*.el')
                        if not any(p.is_relative_to(r) for r in ex_roots)]
            errors.extend(check_interactive_leaks(pkg_files, pkg_api, entry.name, check_undeclared=True))
            errors.extend(check_interactive_leaks(ex_files, pkg_api, entry.name, check_undeclared=False))
            errors.extend(check_chained_autoloads(entry))
            for ex_root in ex_roots:
                ex_entry = ex_root / (ex_root.name + '.el')
                ex_api, ex_errs = declarations(ex_entry)
                errors.extend(ex_errs)
                ex_pkg_files = [ex_entry] + sorted((ex_root / 'lisp').rglob('*.el'))
                errors.extend(check_interactive_leaks(ex_pkg_files, ex_api, ex_entry.name, check_undeclared=True))
                errors.extend(check_chained_autoloads(ex_entry))
        for installer in (workspace / 'etaf-install.el', workspace.parent / 'etaf-install.el'):
            if installer.is_file():
                inst_api, inst_errors = declarations(installer)
                errors.extend(inst_errors)
                errors.extend(check_interactive_leaks([installer], inst_api, installer.name, check_undeclared=True))
                errors.extend(check_chained_autoloads(installer))
                break
    errors = sorted(set(errors))
    if errors:
        print('\n'.join(errors), file=sys.stderr)
        return 1
    print('Public API declarations and consumer boundaries OK')
    return 0


if __name__ == '__main__': sys.exit(main())
