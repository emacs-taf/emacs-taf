#!/usr/bin/env python3
"""refscope: which units must be re-checked after a change.

A general change-impact tool. The engine (graph, reverse lookup, propagation,
grading, ordering) is language and project agnostic. Two kinds of plugin supply
the parts that are not:

  scoper     turns a directory tree into delivery units, each with the files it
             owns, the public symbols it exports and the units it requires
  extractor  turns one source file into the symbols it defines and the symbols
             it references

Current plugins: scoper `emacs` (one root entry plus lisp/ per unit, requires
read from Package-Requires) and extractor `elisp` (defun / defmacro / defvar /
cl-defstruct into symbols). Adding a language or a project layout means adding
one plugin, not touching the engine.

Commands:
  stats                  graph size and totals
  impact --package PKG   which units reference PKG's symbols
  impact --symbol SYM    which units reference SYM
  compare --package PKG  symbol-level scope beside package-level scope
  plan --changed PATH…   the units to re-check, with level and reason
  run --changed PATH…    execute the plan (L1 compile, L2 test); --yes to act

Reusing scripts/check-api.py (tokenizer, definition regex, Commentary parser)
keeps refscope and the API boundary gate from disagreeing about symbol ownership.
"""
import argparse
import concurrent.futures
import importlib.util
from pathlib import Path
import re
import shutil
import subprocess
import sys
from typing import NamedTuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
import _vcs
import elisp_sexp
import workspace_layout

CHECK_API = Path(__file__).resolve().parent / 'check-api.py'
TOKEN = re.compile(r"[^\s()\[\]'`,;\"]+")
BARE_DEFVAR = re.compile(r"(?<!['`])\(defvar\s+([^\s()]+)\s*\)")
LEVELS = ('L1', 'L2')


def load_check(path=CHECK_API):
    """Import scripts/check-api.py, the single source of symbol ownership."""
    spec = importlib.util.spec_from_file_location('checkapi', str(path))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def mask(source):
    """Blank out comments and strings, keeping length and newlines."""
    return re.sub(r'"(?:\\.|[^"\\])*"|;[^\n]*',
                  lambda m: re.sub(r"[^\n]", " ", m.group(0)), source)


# --- engine -------------------------------------------------------------

class Unit(NamedTuple):
    """One delivery unit as the scoper describes it."""
    name: str
    root: Path
    entry: Path
    files: list
    requires: set
    public: set


class Graph(NamedTuple):
    units: dict
    owners: dict
    refs: dict
    conflicts: dict
    by_file: dict

    @property
    def public(self):
        """Public symbols per unit, for callers that only need the export list."""
        return {name: unit.public for name, unit in self.units.items()}

    @property
    def requires(self):
        """Required unit names per unit."""
        return {name: unit.requires for name, unit in self.units.items()}


def pick(extractors, path):
    """The first extractor that claims PATH, or None when no plugin handles it."""
    for extractor in extractors:
        if extractor.matches(path):
            return extractor
    return None


def build(root, check, stream=None, scoper=None, extractors=None):
    """Map every symbol to its owning unit and every reference site back to it.

    A symbol two units both define is ambiguous, not decided by directory
    order: report it and leave it unowned, because crediting one claimant makes
    every reference to it a false edge between the two.
    """
    scoper = scoper or EmacsScoper(check)
    extractors = extractors or [ElispExtractor(check)]
    units = scoper.units(root)

    claimed, by_file = {}, {}
    for name, unit in units.items():
        for file in unit.files:
            extractor = pick(extractors, file)
            if extractor is None:
                continue
            defined = extractor.definitions(file)
            by_file[file.resolve()] = defined
            for symbol in defined:
                claimed.setdefault(symbol, set()).add(name)
        for symbol in unit.public:
            claimed.setdefault(symbol, set()).add(name)

    owners, conflicts = {}, {}
    for symbol, names in claimed.items():
        if len(names) > 1:
            conflicts[symbol] = sorted(names)
        else:
            owners[symbol] = next(iter(names))
    stream = sys.stderr if stream is None else stream
    for symbol in sorted(conflicts):
        print(f'warning: {symbol} is claimed by {", ".join(conflicts[symbol])}; '
              'it stays unowned and out of every scope', file=stream)

    refs = {}
    for name, unit in units.items():
        for file in unit.files:
            extractor = pick(extractors, file)
            if extractor is None:
                continue
            for symbol, line in extractor.references(file):
                if symbol in owners:
                    refs.setdefault(symbol, []).append((name, file, line))
    return Graph(units, owners, refs, conflicts, by_file)


def consumers_of_symbol(graph, symbol):
    """Return the owner of SYMBOL and the other units that reference it."""
    provider = graph.owners.get(symbol)
    if not provider:
        return None, {}
    found = {}
    for name, file, line in graph.refs.get(symbol, ()):
        if name != provider:
            found.setdefault(name, []).append((file, line))
    return provider, found


def scope_for_package(graph, target):
    """Symbols of TARGET that another unit references, grouped by consumer."""
    own_symbols = {s for s, name in graph.owners.items() if name == target}
    result = {}
    for symbol in sorted(own_symbols):
        for name, file, line in graph.refs.get(symbol, ()):
            if name != target:
                result.setdefault(name, {}).setdefault(symbol, []).append((file, line))
    return result


# --- planning -----------------------------------------------------------

class Impact(NamedTuple):
    """What one unit must redo, and the evidence that put it in scope."""
    unit: str
    levels: tuple
    reasons: tuple


def plan_scope(graph, changed_paths):
    """Group the affected units by level for a set of changed files.

    L1 and L2 for a unit that changed, for any consumer referencing a changed
    symbol, and for consumers of a unit whose internal implementation changed
    (because private helpers back the unit's public API). L1 only for a unit
    that merely requires a changed unit without referencing its symbols.
    """
    changed = {Path(path).resolve() for path in changed_paths}
    impacts, touched, symbols, internal_changed = {}, set(), set(), set()

    for name, unit in graph.units.items():
        hit = [file for file in unit.files if file.resolve() in changed]
        if not hit:
            tests_dir = (unit.root / 'tests').resolve()
            if any(p.suffix == '.el' and tests_dir in p.parents for p in changed):
                impacts[name] = Impact(name, LEVELS, ('changed tests',))
            continue
        touched.add(name)
        impacts[name] = Impact(name, LEVELS, ('changed',))
        for file in hit:
            file_syms = graph.by_file.get(file.resolve(), ())
            symbols.update(file_syms)
            if any(sym not in unit.public for sym in file_syms):
                internal_changed.add(name)

    for symbol in sorted(symbols):
        provider = graph.owners.get(symbol)
        if provider is None:
            continue
        for name, _file, _line in graph.refs.get(symbol, ()):
            if name == provider:
                continue
            _add_consumer(impacts, name, f'uses {symbol}')

    for provider in sorted(internal_changed):
        for consumer in sorted(scope_for_package(graph, provider)):
            if consumer not in impacts:
                _add_consumer(impacts, consumer, f'uses {provider} (internal)')

    return _add_transitive(graph, impacts, touched)


TOOL_TRIGGER_FILES = frozenset({
    'workspace.json',
    'release-dependencies.json',
    'doc-coupling.json',
    'manual/etaf-manual/site/src/data/sponsors.json',
    'manual/etaf-manual/book/book.json',
})


def _references_file(text, target_rel):
    """Return True if TEXT references TARGET_REL by path, filename, or Python import."""
    if target_rel in text:
        return True
    p = Path(target_rel)
    name = p.name
    if name in text and ('.' in name or target_rel.startswith('.githooks/')):
        if re.search(rf'(?<![A-Za-z0-9_./-]){re.escape(name)}(?![A-Za-z0-9_.-])', text):
            return True
    if p.suffix == '.py' and p.stem.isidentifier():
        if re.search(rf'(?m)^\s*(?:import|from)\s+{re.escape(p.stem)}\b', text):
            return True
    return False


def plan_tool_tests(root, changed_paths):
    """Return {test_rel: Impact} for tests/tools/test_*.py affected by CHANGED_PATHS."""
    tools_dir = root / 'tests' / 'tools'
    if not tools_dir.is_dir():
        return {}
    test_files = sorted(
        p.relative_to(root).as_posix()
        for p in tools_dir.glob('test_*.py')
        if p.is_file()
    )
    if not test_files:
        return {}

    rel_changed = []
    for p in changed_paths:
        rp = Path(p).resolve()
        try:
            rel = rp.relative_to(root).as_posix()
        except ValueError:
            rel = Path(p).as_posix().lstrip('./')
        if rel not in rel_changed:
            rel_changed.append(rel)

    reasons_by_test = {}
    trigger_paths = []
    test_set = set(test_files)
    for rel in rel_changed:
        if rel in test_set:
            reasons_by_test.setdefault(rel, []).append('changed tool test')
        elif (
            rel.startswith(('scripts/', '.githooks/'))
            and '__pycache__' not in Path(rel).parts
            and not rel.endswith('.elc')
        ) or rel in TOOL_TRIGGER_FILES:
            trigger_paths.append(rel)

    if trigger_paths:
        script_nodes = sorted(
            p.relative_to(root).as_posix()
            for base in ('scripts', '.githooks')
            if (root / base).is_dir()
            for p in (root / base).rglob('*')
            if p.is_file() and '__pycache__' not in p.parts and not p.name.endswith('.elc')
        )
        all_nodes = script_nodes + test_files
        texts = {}
        for node in all_nodes:
            try:
                texts[node] = (root / node).read_text(encoding='utf-8', errors='replace')
            except OSError:
                texts[node] = ''

        for start in trigger_paths:
            queue = [(start, None)]
            seen = {start}
            while queue:
                cur, via = queue.pop(0)
                for cand in all_nodes:
                    if cand == cur or cand in seen:
                        continue
                    if _references_file(texts[cand], cur):
                        seen.add(cand)
                        if cand in test_set:
                            reason = f'uses {start}' if via is None else f'uses {start} (via {via})'
                            bucket = reasons_by_test.setdefault(cand, [])
                            if reason not in bucket:
                                bucket.append(reason)
                        else:
                            queue.append((cand, cand))

    return {
        rel: Impact(rel, ('L2',), tuple(reasons))
        for rel, reasons in sorted(reasons_by_test.items())
    }


def plan_for_symbol(graph, symbol):
    """The affected units for a symbol change, without assuming its file."""
    provider = graph.owners.get(symbol)
    if provider is None:
        return None
    impacts = {provider: Impact(provider, LEVELS, ('changed',))}
    for name, _file, _line in graph.refs.get(symbol, ()):
        if name == provider:
            continue
        _add_consumer(impacts, name, f'uses {symbol}')
    return _add_transitive(graph, impacts, {provider})


def _add_consumer(impacts, name, reason):
    """Record that NAME references a changed symbol, keeping L1 and L2."""
    prior = impacts.get(name)
    if prior is None:
        impacts[name] = Impact(name, LEVELS, (reason,))
    elif reason not in prior.reasons:
        impacts[name] = prior._replace(reasons=prior.reasons + (reason,))


def _add_transitive(graph, impacts, changed_units):
    """Units that merely require a changed unit need a compile, not a test."""
    for name, unit in graph.units.items():
        if name in impacts:
            continue
        shared = unit.requires & changed_units
        if shared:
            impacts[name] = Impact(name, ('L1',), (f'transitive: {sorted(shared)[0]}',))
    return impacts


def execution_layers(graph, names):
    """Group NAMES into dependency layers; units in one layer can run in parallel."""
    pending, layers = set(names), []
    while pending:
        ready = sorted(name for name in pending
                       if not (graph.units[name].requires & pending))
        if not ready:
            layers.append(sorted(pending))
            break
        layers.append(ready)
        pending.difference_update(ready)
    return layers


def execution_order(graph, names):
    """Dependencies first, so a failure stops before its consumers run."""
    return [name for layer in execution_layers(graph, names) for name in layer]


def owner_binary(root):
    """Return the Jujutsu binary that owns ROOT without mixing jjosh and jj."""
    return _vcs.owner_binary(root)


def changed_from_rev(root, rev):
    """Files touched by REV inside ROOT.

    A Jujutsu checkout answers for its own change graph; a Git checkout answers
    through its index. Both report paths relative to ROOT.
    """
    if (root / '.jj').is_dir():
        binary = owner_binary(root)
        if not shutil.which(binary):
            raise SystemExit(f'{binary} is not on PATH; it owns {root}')
        argv = [binary, '--no-pager', 'diff', '--name-only', '-r', rev]
        result = subprocess.run(argv, cwd=str(root), text=True, capture_output=True)
        source = f'{binary} diff'
    else:
        argv = ['git', '-C', str(root), 'diff', '--name-only', rev]
        result = subprocess.run(argv, text=True, capture_output=True)
        source = 'git diff'
    if result.returncode != 0:
        raise SystemExit(f'{source} in {root} failed: {result.stderr.strip()}')
    return [root / name for name in result.stdout.splitlines() if name.strip()]


def resolve_paths(root, paths):
    """Accept paths relative to ROOT or absolute."""
    return [(root / path if not path.is_absolute() else path).resolve() for path in paths]


# --- plugin: scoper -----------------------------------------------------

class EmacsScoper:
    """A directory with one root entry and lisp/ is one delivery unit."""
    name = 'emacs'

    def __init__(self, check):
        self.check = check

    def units(self, root):
        found = {}
        # Layered monorepo uses core/packages/, apps/, games/; legacy flat
        # checkouts use packages/; sibling trees have packages at the root.
        pkg_map = workspace_layout.package_dirs(root)
        candidates = (list(pkg_map.values()) if pkg_map
                      else [d for d in sorted(root.iterdir())
                            if d.is_dir() and not d.name.startswith('.')])
        for directory in candidates:
            if not directory.is_dir() or directory.name.startswith('.'):
                continue
            entries = list(directory.glob('*.el'))
            if len(entries) != 1:
                continue
            entry = entries[0]
            files = [entry] + sorted((directory / 'lisp').glob('*.el'))
            declared, _errors = self.check.declarations(entry)
            found[directory.name] = Unit(
                name=directory.name,
                root=directory,
                entry=entry,
                files=[file for file in files if file.is_file()],
                requires=set(self.check.required(entry) or ()),
                public=set(declared))
        return found


# --- plugin: extractor --------------------------------------------------

class ElispExtractor:
    """Elisp source: definitions and references with their line numbers."""
    name = 'elisp'

    def __init__(self, check):
        self.check = check

    def matches(self, path):
        return path.suffix == '.el'

    def definitions(self, path):
        text = path.read_text(errors='replace')
        masked = mask(text)
        found = {s for s in self.check.DEFINITION.findall(masked)
                 if not s.startswith(',')}
        # A bare `(defvar NAME)' only tells the byte compiler that NAME is
        # special; it defines nothing, so it must not claim ownership.
        declared_only = set(BARE_DEFVAR.findall(masked))
        defined = {s for s in self.check.DEFINITION.findall(
            BARE_DEFVAR.sub(' ', masked)) if not s.startswith(',')}
        found -= declared_only - defined
        found.update(self.check.struct_symbols(text))
        return found

    def references(self, path):
        text = mask(path.read_text(errors='replace'))
        for match in TOKEN.finditer(text):
            yield match.group(0), text.count("\n", 0, match.start()) + 1


# --- command line -------------------------------------------------------

def add_change_arguments(parser):
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument('--changed', nargs='+', type=Path,
                        help='changed files, relative to the root or absolute')
    source.add_argument('--rev', help='use git diff REV in a single-repository root')
    source.add_argument('--symbol', help='a symbol whose contract changed')
    parser.add_argument('--no-transitive', action='store_true',
                        help='omit units that only require a changed unit')
    parser.add_argument('--tools-only', action='store_true',
                        help='only plan/run affected tests/tools/ suites (skip Elisp symbol graph)')


def collect_impacts(graph, root, args, changed=None):
    """Pick the planning route the arguments asked for."""
    if getattr(args, 'symbol', None):
        impacts = plan_for_symbol(graph, args.symbol)
        if impacts is None:
            raise SystemExit(f'unknown symbol: {args.symbol}')
    else:
        paths = collect_changed(root, args) if changed is None else changed
        impacts = plan_scope(graph, paths)
    if getattr(args, 'no_transitive', False):
        impacts = {name: impact for name, impact in impacts.items()
                   if not all(reason.startswith('transitive:')
                              for reason in impact.reasons)}
    return impacts


def collect_changed(root, args):
    if getattr(args, 'rev', None):
        return changed_from_rev(root, args.rev)
    return resolve_paths(root, args.changed)


def print_plan(graph, impacts, root, as_json=False, tool_impacts=None):
    order = execution_order(graph, impacts) if impacts else []
    tools = sorted(tool_impacts or ())
    if as_json:
        import json
        rows = [{'unit': name, 'levels': list(impacts[name].levels),
                 'reasons': list(impacts[name].reasons)} for name in order]
        rows += [{'unit': rel, 'levels': list(tool_impacts[rel].levels),
                  'reasons': list(tool_impacts[rel].reasons), 'kind': 'tool'}
                 for rel in tools]
        print(json.dumps(rows, indent=2))
        return
    if not order and not tools:
        print('nothing to re-check: no unit owns a changed file')
        return
    width = max(len(name) for name in list(order) + tools)
    for name in order:
        impact = impacts[name]
        print(f'{name:<{width}}  {"+".join(impact.levels):<6}  {"; ".join(impact.reasons)}')
    for rel in tools:
        impact = tool_impacts[rel]
        print(f'{rel:<{width}}  {"+".join(impact.levels):<6}  {"; ".join(impact.reasons)}')
    print()
    parts = []
    if order:
        human = [name for name in order if 'L2' in impacts[name].levels]
        parts.append(f'{len(order)} unit(s): {len(human)} need tests, '
                     f'{len(order) - len(human)} need a compile')
    if tools:
        parts.append(f'{len(tools)} tool test(s)')
    print('; '.join(parts))


def _run_unit(unit, impact):
    """Run compile/test steps for one unit; return (name, error_or_none, output)."""
    steps = []
    if 'L1' in impact.levels:
        steps.append(['make', '-C', str(unit.root), 'compile'])
    if 'L2' in impact.levels:
        steps.append(['make', '-C', str(unit.root), 'test'])
    for step in steps:
        rendered = ' '.join(step)
        print(f'run: {rendered}', flush=True)
        result = subprocess.run(step, text=True, capture_output=True)
        if result.returncode != 0:
            detail = (result.stdout[-2000:] + '\n' + result.stderr[-2000:]).strip()
            return unit.name, f'{unit.name}: {rendered} exited {result.returncode}', detail
    return unit.name, None, ''


def _run_tool_test(root, rel_path):
    """Run one tests/tools unittest file; return (rel_path, error_or_none, output)."""
    step = [sys.executable, '-m', 'unittest', rel_path]
    rendered = f'python3 -m unittest {rel_path}'
    print(f'run: {rendered}', flush=True)
    result = subprocess.run(step, cwd=str(root), text=True, capture_output=True)
    if result.returncode != 0:
        detail = (result.stdout[-2000:] + '\n' + result.stderr[-2000:]).strip()
        return rel_path, f'{rel_path}: {rendered} exited {result.returncode}', detail
    return rel_path, None, ''


def run_plan(graph, impacts, assume_yes=False, jobs=1, tool_impacts=None, root=None):
    """Compile then test each unit in dependency order, plus affected tool tests."""
    layers = execution_layers(graph, impacts) if impacts else []
    order = [name for layer in layers for name in layer]
    tools = sorted(tool_impacts or ())
    if not assume_yes:
        for name in order:
            unit, impact = graph.units[name], impacts[name]
            if 'L1' in impact.levels:
                print(f'would run: make -C {unit.root} compile')
            if 'L2' in impact.levels:
                print(f'would run: make -C {unit.root} test')
        for rel in tools:
            print(f'would run: python3 -m unittest {rel}')
        print('\n(dry run; pass --yes to execute)')
        return 0
    failures = []
    workers = max(1, int(jobs))
    for layer in layers:
        if workers == 1 or len(layer) == 1:
            for name in layer:
                _name, error, detail = _run_unit(graph.units[name], impacts[name])
                if error:
                    if detail:
                        print(detail, file=sys.stderr)
                    failures.append(error)
                    break
        else:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(workers, len(layer))) as pool:
                futures = [pool.submit(_run_unit, graph.units[name], impacts[name]) for name in layer]
                for future in concurrent.futures.as_completed(futures):
                    _name, error, detail = future.result()
                    if error:
                        if detail:
                            print(detail, file=sys.stderr)
                        failures.append(error)
        if failures:
            break
    if not failures and tools:
        tool_root = Path(root).resolve() if root is not None else Path.cwd()
        if workers == 1 or len(tools) == 1:
            for rel in tools:
                _rel, error, detail = _run_tool_test(tool_root, rel)
                if error:
                    if detail:
                        print(detail, file=sys.stderr)
                    failures.append(error)
                    break
        else:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(workers, len(tools))) as pool:
                futures = [pool.submit(_run_tool_test, tool_root, rel) for rel in tools]
                for future in concurrent.futures.as_completed(futures):
                    _rel, error, detail = future.result()
                    if error:
                        if detail:
                            print(detail, file=sys.stderr)
                        failures.append(error)
    if failures:
        print('\n'.join(sorted(failures)), file=sys.stderr)
        return 1
    if tools and not order:
        print(f'ok: {len(tools)} tool test(s) passed')
    elif tools:
        print(f'ok: {len(order)} unit(s) and {len(tools)} tool test(s) passed')
    else:
        print(f'ok: {len(order)} unit(s) passed')
    return 0


def _unquoted_call_heads(source, _check_mod=None):
    """Return set of symbols in unquoted function/macro call position `(SYM ...)'."""
    heads = set()

    def walk(node):
        if not isinstance(node, elisp_sexp.SexpList) or not node.items:
            return
        if node.kind == 'quote':
            if elisp_sexp.atom_name(node.items[0]) in ("'", "`"):
                return
            for sub in node.items[1:]:
                walk(sub)
            return
        if node.kind == 'list':
            first = node.items[0]
            if elisp_sexp.is_symbol(first):
                head = first.value
                if head in ('quote', 'declare-function'):
                    return
                heads.add(head)
                for sub in node.items[1:]:
                    walk(sub)
                return
        for sub in node.items:
            walk(sub)

    for form in elisp_sexp.parse(source):
        walk(form)
    return heads


def check_requires(graph, check_mod, root):
    """Reconcile Package-Requires headers against hard cross-package references across all units.

    Reports:
      - missing: a unit's runtime files hard-require a monorepo provider or invoke its
        un-guarded symbols without listing that provider in Package-Requires.
      - unused: Package-Requires lists a monorepo provider that no runtime, test,
        example or benchmark file references.
    """
    feature_owners = {}
    for name, unit in graph.units.items():
        for f in unit.files:
            src = f.read_text(encoding='utf-8', errors='replace')
            for feat in re.findall(r"\(provide\s+'([^\s()]+)", src):
                feature_owners[feat] = name
    owner_of = {**feature_owners, **graph.owners}
    known = set(graph.units.keys())
    errors = []

    hard_req_re = re.compile(r"\(require\s+'([^\s()]+)\s*\)")
    soft_req_re = re.compile(r"\(require\s+'([^\s()]+)\s+[^\s()]+\s+t\s*\)")
    featurep_re = re.compile(r"\(featurep\s+'([^\s()]+)\)")
    fboundp_re = re.compile(r"\((?:fboundp|boundp)\s+'([^\s()]+)\)")
    decl_fn_re = re.compile(r'\(declare-function\s+([^\s()]+)\s+"([^"]+)"')

    for name, unit in sorted(graph.units.items()):
        declared_raw = check_mod.required(unit.entry)
        if declared_raw is None:
            continue
        declared = set(declared_raw) - {'emacs'}
        hard_deps = set()
        soft_providers = set()

        for f in unit.files:
            raw = f.read_text(encoding='utf-8', errors='replace')
            src = mask(raw)
            file_soft_providers = set()
            file_guarded_syms = set()
            file_runtime_calls = {}
            for m in hard_req_re.finditer(src):
                p = feature_owners.get(m.group(1))
                if p and p != name:
                    hard_deps.add(p)
            for m in soft_req_re.finditer(src):
                p = feature_owners.get(m.group(1))
                if p and p != name:
                    file_soft_providers.add(p)
            for m in featurep_re.finditer(src):
                p = feature_owners.get(m.group(1))
                if p and p != name:
                    file_soft_providers.add(p)
            for m in fboundp_re.finditer(src):
                file_guarded_syms.add(m.group(1))
            for m in decl_fn_re.finditer(raw):
                file_guarded_syms.add(m.group(1))
                p = feature_owners.get(m.group(2))
                if p and p != name:
                    file_soft_providers.add(p)
            for sym in _unquoted_call_heads(raw, check_mod):
                if sym in file_guarded_syms:
                    continue
                p = graph.owners.get(sym)
                if p and p != name:
                    file_runtime_calls.setdefault(p, set()).add(sym)
            soft_providers.update(file_soft_providers)
            for provider, syms in file_runtime_calls.items():
                if provider in file_soft_providers:
                    continue
                unguarded = syms - file_guarded_syms
                if unguarded:
                    hard_deps.add(provider)

        anywhere = set(hard_deps) | set(soft_providers)
        extra_files = []
        for sub in ('tests', 'examples', 'benchmarks'):
            sub_dir = unit.root / sub
            if sub_dir.is_dir():
                extra_files.extend(p for p in sub_dir.rglob('*.el')
                                   if 'fixtures' not in p.relative_to(unit.root).parts)
        for f in unit.files + extra_files:
            for tok in set(check_mod.tokens(f.read_text(encoding='utf-8', errors='replace'))):
                p = owner_of.get(tok)
                if p and p != name:
                    anywhere.add(p)

        rel_entry = unit.entry.resolve().relative_to(root).as_posix()
        for missing in sorted(hard_deps - declared):
            errors.append(f'{rel_entry}: Package-Requires omits {missing}, which runtime sources require')
        for unused in sorted((declared & known) - anywhere):
            errors.append(f'{rel_entry}: Package-Requires declares {unused}, which no source or test uses')

    return errors


CANONICAL_RINGS = {
    'ecss': 0,
    'ekp': 0,
    'ebox': 0,
    'etaf': 1,
    'etaf-ui': 2,
    'etaf-media': 3,
    'etaf-doc': 3,
    'etaf-ext': 3,
    'etaf-gamekit': 3,
    'etaf-devtools': 3,
    'etaf-install': 4,
    'etaf-manual': 4,
}


def _ring_metadata(root, units):
    """Return ({pkg: ring_int}, {pkg: status_str}) for all packages in UNITS."""
    import json
    rings = {}
    statuses = {}
    ws_path = root / 'workspace.json'
    ws_pkgs = {}
    if ws_path.is_file():
        try:
            ws_pkgs = (json.loads(ws_path.read_text(encoding='utf-8')).get('packages') or {})
        except (OSError, ValueError):
            ws_pkgs = {}
    for name, unit in units.items():
        meta = ws_pkgs.get(name) or {}
        statuses[name] = meta.get('status') or 'active'
        if isinstance(meta.get('ring'), int):
            rings[name] = meta['ring']
        elif name in CANONICAL_RINGS:
            rings[name] = CANONICAL_RINGS[name]
        else:
            rel = unit.root.resolve().relative_to(root).as_posix()
            if rel.startswith(('apps/', 'games/', 'manual/')):
                rings[name] = 4
            elif rel.startswith('devtools/'):
                rings[name] = 3
            else:
                rings[name] = 4
    return rings, statuses


def check_rings(graph, check_mod, root):
    """Enforce the 5-Ring unidirectional dependency boundary across all packages.

    Rejects:
      - Any runtime require, Package-Requires, declare-function, load, or
        locate-library from an inner ring pointing to a higher-numbered ring.
      - Any non-incubating package depending on an incubating package.
      - Any runtime `(load "other-pkg")` or `(locate-library "other-pkg")`
        dynamic bypass inside Ring 0..3 packages.
    """
    rings, statuses = _ring_metadata(root, graph.units)
    feature_owners = {}
    for name, unit in graph.units.items():
        feature_owners[name] = name
        for f in unit.files:
            src = f.read_text(encoding='utf-8', errors='replace')
            for feat in re.findall(r"\(provide\s+'([^\s()]+)", src):
                feature_owners[feat] = name

    req_re = re.compile(r"\(require\s+'([^\s()]+)")
    decl_re = re.compile(r'\(declare-function\s+[^\s()]+\s+"([^"]+)"')
    dyn_load_re = re.compile(r'\((?:load|locate-library)\s+"([^"]+)"')
    errors = []

    # Shrink-only allowlist of pre-Wave-6 symbol-level upward ring leaks.
    # Waves 6-7 burn every entry here down to empty.
    legacy_upward_symbol_leaks = frozenset({
        ('ekp', 'etaf-install'),
        ('etaf-doc', 'etaf-install'),
        ('etaf-media', 'etaf-install'),
    })

    for name, unit in sorted(graph.units.items()):
        my_ring = rings[name]
        my_status = statuses[name]
        rel_entry = unit.entry.resolve().relative_to(root).as_posix()

        declared = set(check_mod.required(unit.entry) or ()) - {'emacs'}
        for dep in sorted(declared):
            if dep in rings and dep != name:
                if rings[dep] > my_ring:
                    errors.append(
                        f'{rel_entry}: Ring {my_ring} package `{name}` Package-Requires '
                        f'outer Ring {rings[dep]} package `{dep}`'
                    )
                if statuses[dep] == 'incubating' and my_status != 'incubating':
                    errors.append(
                        f'{rel_entry}: active package `{name}` Package-Requires incubating `{dep}`'
                    )

        for f in unit.files:
            raw = f.read_text(encoding='utf-8', errors='replace')
            src = mask(raw)
            rel_f = f.resolve().relative_to(root).as_posix()
            seen_targets = set()
            for m in req_re.finditer(src):
                target = feature_owners.get(m.group(1))
                if target and target != name:
                    seen_targets.add(('require', target))
            for m in decl_re.finditer(raw):
                target = feature_owners.get(m.group(1))
                if target and target != name:
                    seen_targets.add(('declare-function', target))
            for m in dyn_load_re.finditer(raw):
                lib = Path(m.group(1)).stem
                target = feature_owners.get(lib)
                if target and target != name:
                    seen_targets.add(('dynamic load/locate-library', target))
                    if my_ring <= 3:
                        errors.append(
                            f'{rel_f}: Ring {my_ring} package `{name}` uses dynamic '
                            f'load/locate-library on `{target}`'
                        )
            for sym in _unquoted_call_heads(raw, check_mod):
                target = graph.owners.get(sym)
                if target and target != name and target in rings:
                    if rings[target] > my_ring and (name, target) not in legacy_upward_symbol_leaks:
                        seen_targets.add((f'symbol call `{sym}`', target))
                    elif statuses[target] == 'incubating' and my_status != 'incubating':
                        seen_targets.add((f'symbol call `{sym}`', target))
            for kind, target in sorted(seen_targets):
                if rings[target] > my_ring:
                    errors.append(
                        f'{rel_f}: Ring {my_ring} package `{name}` has upward {kind} '
                        f'to Ring {rings[target]} package `{target}`'
                    )
                if statuses[target] == 'incubating' and my_status != 'incubating':
                    errors.append(
                        f'{rel_f}: active package `{name}` references incubating `{target}` via {kind}'
                    )
    # G-12: Zero-privilege replaceable `etaf-ui` gate.
    # Core engines, core framework, and domain SDKs must stay 100% independent of
    # `etaf-ui`, and `etaf-ui` itself may only depend on `emacs` + `etaf`.
    ui_independent_pkgs = frozenset({
        'ecss', 'ebox', 'ekp', 'etaf', 'etaf-media', 'etaf-doc', 'etaf-gamekit',
    })
    if 'etaf-ui' in graph.units:
        ui_unit = graph.units['etaf-ui']
        ui_rel_entry = ui_unit.entry.resolve().relative_to(root).as_posix()
        ui_declared = set(check_mod.required(ui_unit.entry) or ()) - {'emacs'}
        extra_ui_deps = sorted(ui_declared - {'etaf'})
        if extra_ui_deps:
            errors.append(
                f'{ui_rel_entry}: [G-12 zero-privilege etaf-ui] Package-Requires must only '
                f'declare emacs and etaf, found extra: {", ".join(extra_ui_deps)}'
            )
        for pkg in sorted(ui_independent_pkgs & set(graph.units)):
            p_unit = graph.units[pkg]
            p_rel_entry = p_unit.entry.resolve().relative_to(root).as_posix()
            p_declared = set(check_mod.required(p_unit.entry) or ())
            if 'etaf-ui' in p_declared:
                errors.append(
                    f'{p_rel_entry}: [G-12 zero-privilege etaf-ui] `{pkg}` must stay decoupled '
                    f'from `etaf-ui` (remove etaf-ui from Package-Requires)'
                )
            for f in p_unit.files:
                raw = f.read_text(encoding='utf-8', errors='replace')
                src = mask(raw)
                rel_f = f.resolve().relative_to(root).as_posix()
                for m in req_re.finditer(src):
                    if feature_owners.get(m.group(1)) == 'etaf-ui':
                        errors.append(
                            f'{rel_f}: [G-12 zero-privilege etaf-ui] `{pkg}` requires `etaf-ui` feature `{m.group(1)}`'
                        )
                for m in decl_re.finditer(raw):
                    if feature_owners.get(m.group(1)) == 'etaf-ui':
                        errors.append(
                            f'{rel_f}: [G-12 zero-privilege etaf-ui] `{pkg}` declares from `etaf-ui` library `{m.group(1)}`'
                        )
                for sym in _unquoted_call_heads(raw, check_mod):
                    if graph.owners.get(sym) == 'etaf-ui':
                        errors.append(
                            f'{rel_f}: [G-12 zero-privilege etaf-ui] `{pkg}` calls `etaf-ui` symbol `{sym}`'
                        )

    # G-11: Macro core-package boundary gate (lock core/packages/ to the 10 macro packages).
    core_dir = root / 'core' / 'packages'
    if core_dir.is_dir():
        allowed_core = frozenset({
            'ecss', 'ebox', 'ekp', 'etaf', 'etaf-ui',
            'etaf-doc', 'etaf-media', 'etaf-ext', 'etaf-gamekit', 'etaf-install',
        })
        actual_core = {p.name for p in core_dir.iterdir() if p.is_dir() and not p.name.startswith('.')}
        unexpected_core = sorted(actual_core - allowed_core)
        if unexpected_core:
            errors.append(
                f'core/packages: [G-11 macro-package gate] unexpected core micro-package(s): '
                f'{", ".join(unexpected_core)} (prefer lazy intra-package sub-features over micro-packages)'
            )

    return errors


def match_doc_coupling(root, changed_paths):
    """Return list of triggered doc-coupling rules from root/doc-coupling.json."""
    import fnmatch
    import json

    config_path = root / 'doc-coupling.json'
    if not config_path.is_file():
        return []
    config = json.loads(config_path.read_text(encoding='utf-8'))
    rel_changed = []
    for p in changed_paths:
        rp = Path(p).resolve()
        try:
            rel_changed.append(rp.relative_to(root).as_posix())
        except ValueError:
            rel_changed.append(Path(p).as_posix().lstrip('./'))
    changed_set = set(rel_changed)

    def matches_glob(path, pattern):
        if '**' in pattern:
            prefix = pattern.split('**', 1)[0].rstrip('/')
            return path == prefix or path.startswith(prefix + '/')
        return fnmatch.fnmatchcase(path, pattern)

    hits = []
    for rule in config.get('rules') or []:
        matched_files = sorted(
            p for p in rel_changed
            if any(matches_glob(p, pat) for pat in rule.get('watch') or ())
        )
        if not matched_files:
            continue
        docs = list(rule.get('docs') or [])
        touched_docs = [d for d in docs if d in changed_set]
        untouched_docs = [d for d in docs if d not in changed_set]
        hits.append({
            'id': rule['id'],
            'description': rule.get('description', ''),
            'matched_files': matched_files,
            'docs': docs,
            'touched_docs': touched_docs,
            'untouched_docs': untouched_docs,
        })
    return hits


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1],
                        help="workspace root (default: the checkout holding this script)")
    sub = parser.add_subparsers(dest="command", required=True)

    impact = sub.add_parser("impact", help="units affected by a package or symbol change")
    impact.add_argument("--package")
    impact.add_argument("--symbol")

    compare = sub.add_parser("compare", help="symbol-level scope beside package-level scope")
    compare.add_argument("--package", required=True)

    sub.add_parser("stats", help="graph size and per-unit reference counts")
    sub.add_parser("plugins", help="the extractor and scoper currently in use")

    order_cmd = sub.add_parser("order", help="all units in dependency order (providers first)")
    order_cmd.add_argument("--layers", action="store_true",
                           help="print one parallelizable dependency layer per line")
    order_cmd.add_argument("--paths", action="store_true",
                           help="print repo-relative directory paths instead of bare package names")

    plan = sub.add_parser("plan", help="what to re-check for a set of changed files")
    add_change_arguments(plan)
    plan.add_argument("--json", action="store_true", help="machine-readable output")

    run = sub.add_parser("run", help="execute the plan: compile then test")
    add_change_arguments(run)
    run.add_argument("--yes", action="store_true", help="actually execute; default is a dry run")
    run.add_argument("--jobs", type=int, default=1,
                     help="parallel workers within each dependency layer (default: 1)")

    sub.add_parser("check-requires", help="verify Package-Requires matches cross-package references across all units")
    sub.add_parser("check-rings", help="verify 5-Ring unidirectional dependency boundaries across all units")

    doc_imp = sub.add_parser("doc-impact", help="show documentation coupled to changed files via doc-coupling.json")
    doc_src = doc_imp.add_mutually_exclusive_group(required=True)
    doc_src.add_argument("--changed", nargs="+", type=Path, help="changed files relative to root or absolute")
    doc_src.add_argument("--rev", help="compute changed files from VCS revision")
    doc_imp.add_argument("--json", action="store_true", help="machine-readable output")

    args = parser.parse_args()
    root = args.root.resolve()
    check = load_check()

    if args.command == "plugins":
        print(f'scoper     {EmacsScoper.name}')
        print(f'extractor  {ElispExtractor.name}')
        return 0

    if args.command == "doc-impact":
        import json
        changed = collect_changed(root, args)
        hits = match_doc_coupling(root, changed)
        if args.json:
            print(json.dumps(hits, indent=2))
            return 0
        if not hits:
            print("no coupled documentation impacted")
            return 0
        for hit in hits:
            print(f"[{hit['id']}] {hit['description']}")
            print("  triggered by: " + ", ".join(hit['matched_files']))
            for d in hit['docs']:
                mark = "updated" if d in hit['touched_docs'] else "review"
                print(f"    [{mark}] {d}")
        return 0

    if args.command == "order":
        # Ordering needs only each unit's declared requirements, not the
        # symbol graph, so it skips extraction and stays cheap enough for
        # every Makefile recipe that iterates packages.
        graph = Graph(EmacsScoper(check).units(root), {}, {}, {}, {})
        def fmt(name):
            if args.paths:
                return graph.units[name].root.resolve().relative_to(root).as_posix()
            return name
        if args.layers:
            for layer in execution_layers(graph, graph.units):
                print(' '.join(fmt(name) for name in layer))
        else:
            for name in execution_order(graph, graph.units):
                print(fmt(name))
        return 0

    if args.command in ("plan", "run") and getattr(args, "tools_only", False):
        if getattr(args, "symbol", None):
            raise SystemExit("--tools-only cannot be combined with --symbol")
        tool_impacts = plan_tool_tests(root, collect_changed(root, args))
        if args.command == "plan":
            print_plan(None, {}, root, as_json=args.json, tool_impacts=tool_impacts)
            return 0
        print_plan(None, {}, root, tool_impacts=tool_impacts)
        if not tool_impacts:
            return 0
        print()
        return run_plan(None, {}, assume_yes=args.yes, jobs=args.jobs,
                        tool_impacts=tool_impacts, root=root)

    graph = build(root, check)

    if args.command == "check-requires":
        errs = check_requires(graph, check, root)
        if errs:
            for e in errs:
                print(e, file=sys.stderr)
            return 1
        print(f"Package-Requires OK across {len(graph.units)} packages.")
        return 0

    if args.command == "check-rings":
        errs = check_rings(graph, check, root)
        if errs:
            for e in errs:
                print(e, file=sys.stderr)
            return 1
        print(f"5-Ring dependency boundaries OK across {len(graph.units)} packages.")
        return 0

    if args.command == "stats":
        print(f"packages       {len(graph.units)}")
        print(f"symbols owned  {len(graph.owners)}")
        print(f"symbols public {sum(len(value) for value in graph.public.values())}")
        print(f"references     {sum(len(value) for value in graph.refs.values())}")
        return 0

    if args.command == "plan":
        changed = None if getattr(args, 'symbol', None) else collect_changed(root, args)
        impacts = collect_impacts(graph, root, args, changed=changed)
        tool_impacts = {} if changed is None else plan_tool_tests(root, changed)
        print_plan(graph, impacts, root, as_json=args.json, tool_impacts=tool_impacts)
        return 0

    if args.command == "run":
        changed = None if getattr(args, 'symbol', None) else collect_changed(root, args)
        impacts = collect_impacts(graph, root, args, changed=changed)
        tool_impacts = {} if changed is None else plan_tool_tests(root, changed)
        print_plan(graph, impacts, root, tool_impacts=tool_impacts)
        print()
        return run_plan(graph, impacts, assume_yes=args.yes, jobs=args.jobs,
                        tool_impacts=tool_impacts, root=root)

    if args.command == "impact":
        if args.symbol:
            if args.symbol in graph.conflicts:
                print(f"ambiguous symbol: {args.symbol} is claimed by "
                      f"{', '.join(graph.conflicts[args.symbol])}", file=sys.stderr)
                return 2
            provider, found = consumers_of_symbol(graph, args.symbol)
            if provider is None:
                print(f"unknown symbol: {args.symbol}", file=sys.stderr)
                return 2
            print(f"{args.symbol}  owned by {provider}")
            for name in sorted(found):
                sites = found[name]
                print(f"  {name:<16} {len(sites)} site(s)")
                for file, line in sites[:3]:
                    print(f"      {file.relative_to(root)}:{line}")
            if not found:
                print("  (no external consumer)")
            return 0

        target = args.package
        if target not in graph.units:
            print(f"unknown package: {target}", file=sys.stderr)
            return 2
        scope = scope_for_package(graph, target)
        print(f"symbol-level consumers of {target}: {len(scope)}")
        for name in sorted(scope, key=lambda consumer: -len(scope[consumer])):
            symbols = scope[name]
            used = sum(len(value) for value in symbols.values())
            print(f"  {name:<16} {len(symbols)} symbol(s), {used} site(s)")
        return 0

    target = args.package
    if target not in graph.units:
        print(f"unknown package: {target}", file=sys.stderr)
        return 2
    scope = scope_for_package(graph, target)
    by_package = {name for name, deps in graph.requires.items() if target in deps}
    print(f"package-level dependents of {target}: {len(by_package)}")
    for name in sorted(by_package):
        marker = "" if name in scope else "   (never touches its symbols)"
        print(f"  {name}{marker}")
    print()
    print(f"symbol-level consumers of {target}: {len(scope)}")
    for name in sorted(scope):
        print(f"  {name}  ({len(scope[name])} symbols)")
    print()
    saved = len(by_package) - len(scope)
    if saved > 0:
        print(f"symbol scope is {saved} package(s) smaller than package scope")
    return 0


if __name__ == "__main__":
    sys.exit(main())
