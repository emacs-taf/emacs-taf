#!/usr/bin/env python3
"""End-to-end clean-profile ETAF installation, dependency & GUI smoke verifier.

Runs two complementary verification layers against a clean disposable profile
(never touching ~/.emacs.d or loading local source checkouts):

  1. Dependency & archive integrity audit:
     - Static transitive Package-Requires + external archive capability check
       (verifying every target that needs GNU/NonGNU/MELPA declares it in
       etaf-install's catalog).
     - Parallel per-target isolated clean `etaf-install` checks (each target
       installed alone into an empty package-user-dir, catching hidden missing
       Package-Requires, byte-compile warnings/errors and M-x command leaks).

  2. Clean GUI install + cold-restart functional smoke + screenshot capture:
     - Process #1 (clean GUI Emacs -Q): bootstraps `etaf-install`, runs
       `etaf-install-ensure` with `etaf-install-auto-native t`, checks
       provenance/diagnostics/doctor and captures `*ETAF Packages*`.
     - Process #2 (fresh cold-start GUI Emacs against the same installed ELPA):
       runs `(package-initialize)` only, verifies every target's public
       commands autoload cold before any ETAF feature loads, opens each target,
       runs lightweight non-destructive smoke checks, checks zero new warnings
       or runtime errors, captures a non-focus-stealing window screenshot, and
       verifies clean teardown.

Produces report.json, report.md, report.html and screenshots/*.png under
~/.cache/emacs-taf/install-verify/<timestamp>/ (or --output-dir).
"""
from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
from datetime import datetime
import hashlib
import html as html_mod
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time

SCRIPT_DIR = Path(__file__).resolve().parent
ROOT = SCRIPT_DIR.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import package_archive
import workspace_layout

DEFAULT_LIVE_URL = "https://etaf.top/packages/"
DEFAULT_OUTPUT_ROOT = Path.home() / ".cache" / "emacs-taf" / "install-verify"
DEFAULT_EMACS_APP = Path("/Applications/Emacs.app")

SUITES: dict[str, list[str]] = {
    "daily": [
        "etaf-ui",
        "etaf-posframe",
        "etaf-ext",
        "etaf-hints",
        "etaf-highlight",
        "etaf-translate",
        "etaf-export",
        "etaf-manual",
        "etaf-md",
        "etaf-org",
        "etaf-video-player",
        "etaf-desktop",
        "etaf-telega",
        "etaf-weread",
        "etaf-ncm",
        "etaf-bili",
        "etaf-youtube",
        "etaf-pomodoro",
        "maillist",
        "etaf-xiangqi",
        "etaf-tanks",
    ],
    "core": [
        "etaf-ui",
        "etaf-posframe",
        "etaf-ext",
        "etaf-hints",
        "etaf-highlight",
        "etaf-translate",
        "etaf-export",
        "etaf-manual",
    ],
    "apps": [
        "etaf-md",
        "etaf-org",
        "etaf-video-player",
        "etaf-desktop",
        "etaf-telega",
        "etaf-weread",
        "etaf-ncm",
        "etaf-bili",
        "etaf-youtube",
        "etaf-pomodoro",
        "maillist",
    ],
    "games": [
        "etaf-xiangqi",
        "etaf-tanks",
    ],
}

SMOKE_MD_FIXTURE = """# ETAF Markdown Smoke

Clean archive installation verification fixture for `etaf-md`.

## Checklist & Table

| Component | Status | Notes |
| --- | --- | --- |
| Heading & Prose | Ready | 中文与 English 混排间距检查 |
| Code Block | Ready | Syntax highlighting |
| Math & Mermaid | Ready | Native or fallback rendering |

```elisp
(defun etaf-smoke-hello (name)
  (format "Hello, %s!" name))
```

```mermaid
flowchart LR
  Install[etaf-install] --> Autoload[Cold Start]
  Autoload --> Verify[GUI Smoke]
```

$$
E = mc^2 \\quad \\text{and} \\quad x^2 + y^2 = z^2
$$
"""

SMOKE_ORG_FIXTURE = """#+TITLE: ETAF Org Smoke
#+AUTHOR: ETAF Verify

* ETAF Org Smoke
Clean archive installation verification fixture for =etaf-org=.

** TODO Verify clean Org rendering
中文与 English 混排以及列表与表格展示：

- [X] Package installed cleanly
- [X] Cold-start autoload verified
- [ ] Review screenshot

| Package | Layer | Purpose |
|---------+-------+---------|
| etaf    | Core  | Framework facade |
| etaf-org | App  | Living Org reader |

#+begin_src emacs-lisp
(+ 1 2 3)
#+end_src
"""

_PKG_RELEASE_MOD = None


def pkg_release():
    """Lazily import `scripts/package-release.py` to reuse archive helpers."""
    global _PKG_RELEASE_MOD
    if _PKG_RELEASE_MOD is None:
        spec = importlib.util.spec_from_file_location(
            "etaf_package_release", SCRIPT_DIR / "package-release.py"
        )
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _PKG_RELEASE_MOD = mod
    return _PKG_RELEASE_MOD


def resolve_targets(suite: str, explicit_targets: list[str] | None) -> list[str]:
    """Return the deduplicated ordered target list for this run."""
    if explicit_targets:
        return list(dict.fromkeys(explicit_targets))
    if suite == "all":
        selection = json.loads((ROOT / "release-dependencies.json").read_text(encoding="utf-8"))
        declared = list(selection.get("targets") or sorted(selection["packages"]))
        # Put user-facing daily suite order first, then any remaining targets.
        ordered = [t for t in SUITES["daily"] if t in declared]
        for t in declared:
            if t not in ordered:
                ordered.append(t)
        return ordered
    if suite in SUITES:
        return list(SUITES[suite])
    raise ValueError(f"Unknown suite: {suite!r}; choose from {', '.join([*SUITES, 'all'])}")


def kill_profile_gpg_agent(profile_dir: Path) -> None:
    """Stop any gpg-agent daemon spawned for PROFILE_DIR/elpa/gnupg."""
    gnupg_dir = profile_dir / "elpa" / "gnupg"
    if not gnupg_dir.is_dir():
        return
    gpgconf = shutil.which("gpgconf")
    if gpgconf:
        try:
            subprocess.run(
                [gpgconf, "--homedir", str(gnupg_dir), "--kill", "gpg-agent"],
                capture_output=True,
                timeout=10,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            pass


def build_dev_archive(target_dir: Path) -> Path:
    """Build a trial archive from the current working tree (uncommitted edits included)."""
    pr = pkg_release()
    selection = json.loads((ROOT / "release-dependencies.json").read_text(encoding="utf-8"))
    checkpoint = pr.checkpoint_sources(
        json.loads((ROOT / "workspace.json").read_text(encoding="utf-8"))
    )
    sources: dict[str, Path] = {}
    resources: dict[str, list[str]] = {}
    for name, opts in selection["packages"].items():
        pkg_dir = workspace_layout.package_path(ROOT, name)
        if not pkg_dir.is_dir():
            raise ValueError(f"Missing package directory for {name}: {pkg_dir}")
        sources[name] = pkg_dir
        resources[name] = opts.get("resources", [])
    inst_dir = workspace_layout.package_path(ROOT, "etaf-install")
    sources["etaf-install"] = inst_dir if inst_dir.is_dir() else ROOT
    manifest = package_archive.build(target_dir, sources, resources)
    catalog = pr.build_archive_catalog(ROOT, selection, checkpoint, manifest["packages"], set())
    if catalog:
        manifest["catalog"] = catalog
        (target_dir / "manifest.json").write_text(
            json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
        package_archive.verify(target_dir)
    return target_dir


def fetch_archive_manifest(archive_source: str) -> dict:
    """Read schema-2 manifest.json from a local archive directory or HTTPS URL."""
    pr = pkg_release()
    if archive_source.startswith(("https://", "http://")):
        url = archive_source.rstrip("/") + "/manifest.json"
        with pr.direct_urlopen(url, timeout=30) as resp:
            return json.loads(resp.read().decode("utf-8"))
    path = Path(archive_source).resolve() / "manifest.json"
    if not path.is_file():
        raise ValueError(f"Archive manifest not found: {path}")
    return json.loads(path.read_text(encoding="utf-8"))


def mirror_remote_archive(live_url: str, dest_dir: Path) -> tuple[Path, dict]:
    """Download and SHA-256 verify a remote ETAF archive locally once for parallel batch checks."""
    pr = pkg_release()
    base = live_url.rstrip("/") + "/"
    manifest = fetch_archive_manifest(live_url)
    dest_dir.mkdir(parents=True, exist_ok=True)
    with pr.direct_urlopen(base + "archive-contents", timeout=30) as resp:
        (dest_dir / "archive-contents").write_bytes(resp.read())
    (dest_dir / "manifest.json").write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )

    def _download_pkg(item: dict) -> None:
        filename = item["file"]
        expected_sha = item["sha256"]
        with pr.direct_urlopen(base + filename, timeout=60) as resp:
            blob = resp.read()
        actual_sha = hashlib.sha256(blob).hexdigest()
        if actual_sha != expected_sha:
            raise ValueError(
                f"Live archive checksum mismatch for {filename}: expected {expected_sha}, got {actual_sha}"
            )
        (dest_dir / filename).write_bytes(blob)

    packages = manifest.get("packages") or []
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        futures = [pool.submit(_download_pkg, item) for item in packages]
        for fut in futures:
            fut.result()
    package_archive.verify(dest_dir)
    return dest_dir, manifest


def parse_elpa_archive_contents(path: Path) -> dict[str, dict]:
    """Parse minimal package name, version and requirements from an ELPA archive-contents file."""
    if not path.is_file():
        return {}
    text = path.read_text(encoding="utf-8", errors="replace")
    # Tokenize Emacs Lisp archive-contents (schema: (1 (pkg . [ver reqs doc type ...]) ...)).
    tokens = re.findall(r'"(?:\\.|[^"\\])*"|\(|\)|\[|\]|\.|[^\s()\[\]]+', text)
    idx = 0
    n = len(tokens)

    def parse_sexp():
        nonlocal idx
        if idx >= n:
            return None
        tok = tokens[idx]
        idx += 1
        if tok == "(":
            items = []
            while idx < n and tokens[idx] != ")":
                if tokens[idx] == ".":
                    idx += 1
                    cdr = parse_sexp()
                    if idx < n and tokens[idx] == ")":
                        idx += 1
                    return ("__CONS__", items, cdr)
                items.append(parse_sexp())
            if idx < n:
                idx += 1
            return items
        if tok == "[":
            items = []
            while idx < n and tokens[idx] != "]":
                items.append(parse_sexp())
            if idx < n:
                idx += 1
            return ("__VEC__", items)
        if tok.startswith('"') and tok.endswith('"'):
            return tok[1:-1]
        return tok

    root = parse_sexp()
    result: dict[str, dict] = {}
    if not isinstance(root, list):
        return result
    for entry in root[1:]:
        if (
            isinstance(entry, tuple)
            and len(entry) == 3
            and entry[0] == "__CONS__"
            and entry[1]
            and isinstance(entry[2], tuple)
            and entry[2][0] == "__VEC__"
        ):
            name = str(entry[1][0])
            vec = entry[2][1]
            ver_list = vec[0] if len(vec) > 0 and isinstance(vec[0], list) else []
            version = ".".join(str(v) for v in ver_list)
            reqs_raw = vec[1] if len(vec) > 1 and isinstance(vec[1], list) else []
            reqs = []
            for req in reqs_raw:
                if isinstance(req, list) and len(req) >= 2:
                    rname = str(req[0])
                    rver = (
                        ".".join(str(v) for v in req[1])
                        if isinstance(req[1], list)
                        else str(req[1])
                    )
                    reqs.append((rname, rver))
            result[name] = {"version": version, "requirements": reqs}
    return result


# Built-in Emacs libraries commonly declared in third-party Package-Requires.
EMACS_BUILTINS = {
    "emacs",
    "cl-lib",
    "seq",
    "let-alist",
    "map",
    "nadvice",
    "project",
    "xref",
    "org",
    "jsonrpc",
    "eglot",
    "tramp",
    "python",
    "flymake",
    "soap-client",
    "track-changes",
    "external-completion",
    "svg",
}


def audit_archive_dependencies(
    manifest: dict,
    targets: list[str],
    standard_archives_dir: Path | None = None,
) -> dict:
    """Statically audit transitive Package-Requires and etaf-install archive capabilities."""
    pr = pkg_release()
    etaf_pkgs = {item["name"]: item for item in manifest.get("packages") or []}
    catalog = manifest.get("catalog") or {}
    # Fall back to workspace catalog if a local archive omitted manifest['catalog'].
    if not catalog:
        inst_targets, _ = pr._parse_installer_catalog(pr.installer_catalog_path(ROOT))
        catalog = inst_targets

    # Load external archive indexes (gnu, nongnu, melpa) if a snapshot is available.
    external_index: dict[str, dict[str, dict]] = {}
    if standard_archives_dir and standard_archives_dir.is_dir():
        for arch in ("gnu", "nongnu", "melpa"):
            external_index[arch] = parse_elpa_archive_contents(
                standard_archives_dir / arch / "archive-contents"
            )

    def find_external(
        dep: str, min_ver: str, preferred_archives: set[str]
    ) -> tuple[str | None, dict | None]:
        # Prefer archives the target already declared in `etaf-install--targets'
        # so dual-hosted packages (e.g. `posframe' on GNU+MELPA or
        # `visual-fill-column' on NonGNU+MELPA) don't flag false missing caps.
        all_arches = ("gnu", "nongnu", "melpa")
        ordered = [a for a in all_arches if a in preferred_archives] + [
            a for a in all_arches if a not in preferred_archives
        ]
        for arch in ordered:
            rec = external_index.get(arch, {}).get(dep)
            if rec and (not min_ver or pr.compare_versions(rec["version"], min_ver) >= 0):
                return arch, rec
        for arch in ordered:
            rec = external_index.get(arch, {}).get(dep)
            if rec:
                return arch, rec
        return None, None

    per_target = []
    all_errors: list[str] = []
    all_warnings: list[str] = []

    for target in targets:
        errors: list[str] = []
        warnings: list[str] = []
        needed_archives: set[str] = set()
        closure: list[str] = []

        if target not in etaf_pkgs:
            errors.append(f"target {target} is missing from archive manifest")
            per_target.append(
                {
                    "target": target,
                    "ok": False,
                    "version": None,
                    "closure": [],
                    "needed_archives": [],
                    "declared_capabilities": [],
                    "errors": errors,
                    "warnings": warnings,
                }
            )
            all_errors.extend(f"{target}: {e}" for e in errors)
            continue

        declared_caps = set((catalog.get(target) or {}).get("capabilities") or [])
        seen: set[str] = set()
        stack: list[tuple[str, str, str]] = [(target, "", "target")]

        while stack:
            pkg, min_ver, requester = stack.pop()
            if pkg == "emacs":
                continue
            if pkg in etaf_pkgs:
                actual_ver = etaf_pkgs[pkg]["version"]
                if min_ver and pr.compare_versions(actual_ver, min_ver) < 0:
                    errors.append(
                        f"{requester} requires {pkg} >= {min_ver}, but archive has {actual_ver}"
                    )
                elif (
                    requester in etaf_pkgs
                    and min_ver
                    and pr.compare_versions(min_ver, actual_ver) < 0
                ):
                    warnings.append(
                        f"{requester} pins older {pkg} {min_ver} (archive has {actual_ver})"
                    )
                if pkg not in seen:
                    seen.add(pkg)
                    if pkg != target:
                        closure.append(pkg)
                    for dep, dep_ver in etaf_pkgs[pkg].get("requirements") or []:
                        stack.append((dep, dep_ver, pkg))
            elif pkg in EMACS_BUILTINS:
                continue
            else:
                arch, rec = find_external(pkg, min_ver, declared_caps)
                if arch and rec:
                    needed_archives.add(arch)
                    if min_ver and pr.compare_versions(rec["version"], min_ver) < 0:
                        errors.append(
                            f"{requester} requires external {pkg} >= {min_ver}, but {arch} has {rec['version']}"
                        )
                    if pkg not in seen:
                        seen.add(pkg)
                        closure.append(f"{pkg}@{arch}")
                        for dep, dep_ver in rec.get("requirements") or []:
                            stack.append((dep, dep_ver, pkg))
                elif external_index:
                    errors.append(
                        f"{requester} requires {pkg} >= {min_ver}, not found in etaf/gnu/nongnu/melpa"
                    )
                else:
                    warnings.append(
                        f"external dependency {pkg} ({min_ver}) not checked statically (no standard archive index)"
                    )

        missing_caps = sorted(needed_archives - declared_caps)
        if missing_caps:
            errors.append(
                f"etaf-install catalog missing archive capability {missing_caps} "
                f"(needed by closure: {sorted(needed_archives)}, declared: {sorted(declared_caps)})"
            )

        ok = not errors
        per_target.append(
            {
                "target": target,
                "ok": ok,
                "version": etaf_pkgs[target]["version"],
                "closure": sorted(closure),
                "needed_archives": sorted(needed_archives),
                "declared_capabilities": sorted(declared_caps),
                "errors": errors,
                "warnings": sorted(set(warnings)),
            }
        )
        all_errors.extend(f"{target}: {e}" for e in errors)
        all_warnings.extend(f"{target}: {w}" for w in sorted(set(warnings)))

    return {
        "ok": not all_errors,
        "targets": per_target,
        "errors": all_errors,
        "warnings": all_warnings,
    }


def run_isolated_dep_checks(
    archive_dir: Path,
    emacs_bin: str,
    targets: list[str],
    etaf_names: list[str],
    standard_archives_dir: Path | None,
    jobs: int,
    logs_dir: Path,
) -> dict:
    """Install each target alone in its own clean profile (collects all failures)."""
    pr = pkg_release()
    smoke = SCRIPT_DIR / "install-smoke.el"
    logs_dir.mkdir(parents=True, exist_ok=True)
    run_targets = [t for t in targets if t != "etaf-install"]

    def _check_one(target: str, standard_base: str | None) -> dict:
        started = time.monotonic()
        log_file = logs_dir / f"isolated-{target}.log"
        profile_dir = Path(tempfile.mkdtemp(prefix=f"etaf-iso-{target}-"))
        try:
            env = dict(
                os.environ,
                ETAF_INSTALL_ARCHIVE=str(archive_dir),
                ETAF_INSTALL_PROFILE=str(profile_dir),
                ETAF_INSTALL_TARGET=target,
            )
            env.pop("EMACSLOADPATH", None)
            env.pop("ETAF_INSTALL_DIRECT", None)
            env.pop("ETAF_INSTALL_STANDARD_ARCHIVES", None)
            if standard_base:
                env["ETAF_INSTALL_STANDARD_ARCHIVES"] = standard_base
                for var in pr.PROXY_ENV_VARS:
                    env.pop(var, None)
            proc = subprocess.Popen(
                [emacs_bin, "-Q", "--batch", "-l", str(smoke)],
                cwd=str(profile_dir),
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                start_new_session=True,
            )
            try:
                stdout, stderr = proc.communicate(timeout=pr.INSTALL_TIMEOUT)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                stdout, stderr = proc.communicate()
                log_file.write_bytes(stdout + b"\n--- stderr ---\n" + stderr)
                return {
                    "target": target,
                    "status": "timeout",
                    "seconds": round(time.monotonic() - started, 2),
                    "error": f"Timed out after {pr.INSTALL_TIMEOUT}s",
                    "diagnostics": [],
                    "log": str(log_file),
                }
            log_file.write_bytes(stdout + b"\n--- stderr ---\n" + stderr)
            text = (stdout + b"\n" + stderr).decode("utf-8", errors="replace")
            diagnostics = pr.scan_diagnostics(text, etaf_names, True)
            if proc.returncode != 0:
                tail = "\n".join(text.strip().splitlines()[-12:])
                return {
                    "target": target,
                    "status": "failed",
                    "seconds": round(time.monotonic() - started, 2),
                    "error": f"exit={proc.returncode}: {tail}",
                    "diagnostics": diagnostics[:12],
                    "log": str(log_file),
                }
            if diagnostics:
                return {
                    "target": target,
                    "status": "failed",
                    "seconds": round(time.monotonic() - started, 2),
                    "error": f"{len(diagnostics)} compile/load diagnostic(s)",
                    "diagnostics": diagnostics[:12],
                    "log": str(log_file),
                }
            try:
                payload = json.loads(stdout.decode("utf-8", errors="replace"))
            except json.JSONDecodeError as exc:
                return {
                    "target": target,
                    "status": "failed",
                    "seconds": round(time.monotonic() - started, 2),
                    "error": f"invalid JSON from install-smoke.el: {exc}",
                    "diagnostics": [],
                    "log": str(log_file),
                }
            return {
                "target": target,
                "status": "ok",
                "seconds": round(time.monotonic() - started, 2),
                "packages": sorted(payload.get("packages") or []),
                "diagnostics": [],
                "log": str(log_file),
            }
        finally:
            kill_profile_gpg_agent(profile_dir)
            shutil.rmtree(profile_dir, ignore_errors=True)

    results_by_target: dict[str, dict] = {}
    ctx = (
        pr.serve_standard_archives(standard_archives_dir)
        if standard_archives_dir
        else contextlib.nullcontext(None)
    )
    with ctx as standard_base:
        workers = max(1, min(jobs, len(run_targets) or 1))
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            futs = {pool.submit(_check_one, t, standard_base): t for t in run_targets}
            done_count = 0
            for fut in concurrent.futures.as_completed(futs):
                res = fut.result()
                results_by_target[res["target"]] = res
                done_count += 1
                mark = "PASS" if res["status"] == "ok" else "FAIL"
                extra = f" — {res['error'].splitlines()[0]}" if res["status"] != "ok" else ""
                print(
                    f"  [deps {done_count:2d}/{len(run_targets):2d}] {res['target']:<18} "
                    f"{mark} ({res['seconds']:.1f}s){extra}",
                    flush=True,
                )

    ordered = [results_by_target[t] for t in run_targets if t in results_by_target]
    failed = [r for r in ordered if r["status"] != "ok"]
    return {
        "ok": len(failed) == 0,
        "total": len(ordered),
        "passed": len(ordered) - len(failed),
        "failed": len(failed),
        "results": ordered,
    }


### GUI Emacs Process Orchestration & Non-Focus-Stealing Capture


def scan_gui_compile_diagnostics(text: str, etaf_names: list[str] | set[str]) -> list[str]:
    """Extract compile/load diagnostics attributable to ETAF packages from GUI *Compile-Log*.

    GUI Emacs writes `Compiling file /.../elpa/<pkg>-<ver>/...' and
    `Entering directory '/.../elpa/<pkg>-<ver>/'`, whereas batch mode omits `file'.
    Track both forms so third-party MELPA warnings (such as `telega') never
    masquerade as ETAF diagnostics.
    """
    names = set(etaf_names)
    diagnostics: list[str] = []
    current_package: str | None = None
    diag_re = re.compile(
        r"\bWarning(?: \([^\n]*\))?:|(?:^|\s)Error(?::| in | \()|^Eager macro-expansion failure:"
    )
    for line in text.splitlines():
        compiled = re.search(r"\bCompiling (?:file )?(\S+)", line)
        if compiled:
            found = re.search(r"/elpa/([a-z][a-z0-9-]*)-[0-9]", compiled.group(1))
            current_package = found.group(1) if found else None
        else:
            entered = re.search(r"\b(?:Entering|Leaving) directory [‘'\"](\S+)", line)
            checked = re.search(r"\bChecking \S*/elpa/([a-z][a-z0-9-]*)-[0-9]", line)
            generated = re.search(r"\bGEN\s+([a-z][a-z0-9-]*)-autoloads\.el", line)
            if entered:
                found = re.search(r"/elpa/([a-z][a-z0-9-]*)-[0-9]", entered.group(1))
                current_package = found.group(1) if found else None
            elif checked:
                current_package = checked.group(1)
            elif generated:
                current_package = generated.group(1)
        if not diag_re.search(line):
            continue
        if current_package and current_package not in names:
            continue
        diagnostics.append(line)
    return diagnostics


def collect_host_exec_path() -> list[str]:
    """Return sensible host PATH entries so GUI Emacs.app sees Homebrew CLIs and ~/.telega."""
    raw = os.environ.get("PATH", "").split(os.pathsep)
    extras = [
        "/opt/homebrew/bin",
        "/opt/homebrew/sbin",
        "/usr/local/bin",
        str(Path.home() / ".telega"),
        str(Path.home() / ".local" / "bin"),
    ]
    seen: set[str] = set()
    result: list[str] = []
    for item in [*extras, *raw]:
        if item and item not in seen and os.path.isdir(item):
            seen.add(item)
            result.append(item)
    return result


def emacsclient_eval(server_name: str, expr: str, timeout: int = 60) -> str:
    """Evaluate EXPR on SERVER_NAME and return raw decoded string value."""
    cmd = ["emacsclient", "-s", server_name, "--eval", expr]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=False)
    if proc.returncode != 0:
        msg = (proc.stderr or proc.stdout).strip()
        raise RuntimeError(f"emacsclient failed ({proc.returncode}): {msg}")
    out = proc.stdout.strip()
    # Emacs prints returned strings as double-quoted Lisp string literals.
    if len(out) >= 2 and out[0] == '"' and out[-1] == '"':
        return json.loads(out)
    return out


def emacsclient_json(server_name: str, expr: str, timeout: int = 60) -> object:
    """Evaluate EXPR returning a JSON string on SERVER_NAME and parse it."""
    raw = emacsclient_eval(server_name, expr, timeout=timeout)
    return json.loads(raw)


def launch_clean_gui_emacs(
    *,
    phase: str,
    server_name: str,
    profile_dir: Path,
    native_dir: Path,
    fixtures_dir: Path,
    state_dir: Path,
    archive_url: str,
    standard_base: str | None,
    native_url: str | None,
    fetch_native: bool,
    targets: list[str],
    emacs_app: Path,
    wait_seconds: int = 45,
) -> dict:
    """Start a clean background GUI Emacs -Q instance and wait until its server is ready."""
    boot_dir = profile_dir / f"boot-{phase}"
    boot_dir.mkdir(parents=True, exist_ok=True)
    cfg_file = boot_dir / "config.json"
    ready_file = boot_dir / "ready.json"
    boot_el = boot_dir / "boot.el"
    if ready_file.exists():
        ready_file.unlink()

    cfg = {
        "phase": phase,
        "server_name": server_name,
        "profile": str(profile_dir.resolve()),
        "elpa": str((profile_dir / "elpa").resolve()),
        "native_dir": str(native_dir.resolve()),
        "fixtures_dir": str(fixtures_dir.resolve()),
        "state_dir": str(state_dir.resolve()),
        "archive": archive_url,
        "standard_archives": standard_base,
        "native_url": native_url,
        "fetch_native": fetch_native,
        "targets": targets,
        "ready_file": str(ready_file.resolve()),
        "exec_path": collect_host_exec_path(),
    }
    cfg_file.write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")

    verify_el = (SCRIPT_DIR / "install-gui-verify.el").resolve()
    boot_el.write_text(
        ";;; -*- lexical-binding: t; -*-\n"
        f"(load {json.dumps(str(verify_el))} nil t)\n"
        f"(etaf-verify-boot {json.dumps(str(cfg_file.resolve()))})\n",
        encoding="utf-8",
    )

    if sys.platform != "darwin":
        raise RuntimeError(
            "Clean GUI verification currently targets macOS Emacs.app (use --no-gui on Linux/headless hosts)"
        )
    if not emacs_app.is_dir():
        raise RuntimeError(f"Emacs.app not found: {emacs_app}")

    # -g: launch in background without activating or stealing user focus.
    subprocess.Popen(
        [
            "open",
            "-g",
            "-n",
            "-a",
            str(emacs_app),
            "--args",
            "-Q",
            "-l",
            str(boot_el),
            "-NSAppSleepDisabled",
            "YES",
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )

    deadline = time.monotonic() + wait_seconds
    while time.monotonic() < deadline:
        if ready_file.is_file() and ready_file.stat().st_size > 2:
            try:
                info = json.loads(ready_file.read_text(encoding="utf-8"))
                # Verify emacsclient actually responds on server_name.
                emacsclient_eval(server_name, "(emacs-pid)", timeout=5)
                return info
            except Exception:
                pass
        time.sleep(0.4)
    raise RuntimeError(f"GUI Emacs ({phase}) did not become ready within {wait_seconds}s")


def stop_gui_emacs(server_name: str, pid: int | None) -> None:
    """Gracefully terminate the owned GUI Emacs instance and verify its PID exits."""
    try:
        subprocess.run(
            ["emacsclient", "-s", server_name, "--eval", "(kill-emacs 0)"],
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        pass

    if not pid:
        return
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return
        except PermissionError:
            return
        time.sleep(0.25)

    # Confirm the PID is still an Emacs process before signaling.
    try:
        comm = subprocess.run(
            ["ps", "-p", str(pid), "-o", "comm="],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        ).stdout.strip()
        if "emacs" in comm.lower():
            os.kill(pid, signal.SIGTERM)
            time.sleep(1.0)
            try:
                os.kill(pid, 0)
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
    except OSError:
        pass


def list_emacs_windows_macos(pid: int) -> list[dict]:
    """Return macOS CGWindow records belonging to Emacs PID."""
    if not shutil.which("pi-skill"):
        return []
    proc = subprocess.run(
        ["pi-skill", "macos-desktop-control", "windows", "--all", "--json"],
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
    )
    if proc.returncode != 0:
        return []
    try:
        data = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return []
    return [
        w
        for w in data.get("items", [])
        if w.get("pid") == pid and w.get("width", 0) > 40 and w.get("height", 0) > 40
    ]


def png_dimensions(path: Path) -> tuple[int, int] | None:
    """Read PNG width/height from IHDR header, or None if invalid."""
    try:
        head = path.read_bytes()[:24]
    except OSError:
        return None
    if len(head) < 24 or head[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    return struct.unpack(">II", head[16:24])


def capture_window_macos(pid: int, out_path: Path, capture_child: bool = False) -> dict:
    """Capture the Emacs GUI window (and optional floating child-frame) without stealing focus."""
    windows = list_emacs_windows_macos(pid)
    if not windows:
        return {"ok": False, "error": f"no macOS window found for Emacs pid={pid}"}
    # Main window: layer 0 with title, or largest area.
    titled = [w for w in windows if w.get("layer") == 0 and (w.get("title") or "").strip()]
    candidates = titled or [w for w in windows if w.get("layer") == 0] or windows
    main_win = max(candidates, key=lambda w: w.get("width", 0) * w.get("height", 0))
    main_cgid = str(main_win["cg_window_id"])

    out_path.parent.mkdir(parents=True, exist_ok=True)
    proc = subprocess.run(
        ["screencapture", "-x", "-o", "-l", main_cgid, str(out_path)],
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
    )
    dims = png_dimensions(out_path) if proc.returncode == 0 else None
    if proc.returncode != 0 or not dims:
        return {
            "ok": False,
            "error": (proc.stderr or proc.stdout or f"screencapture exit={proc.returncode}").strip(),
        }

    result: dict = {
        "ok": True,
        "path": str(out_path),
        "width": dims[0],
        "height": dims[1],
        "window_id": main_cgid,
    }

    if capture_child:
        children = [w for w in windows if str(w.get("cg_window_id")) != main_cgid]
        if children:
            child_win = max(children, key=lambda w: w.get("width", 0) * w.get("height", 0))
            child_path = out_path.with_name(out_path.stem + "-panel" + out_path.suffix)
            cproc = subprocess.run(
                ["screencapture", "-x", "-o", "-l", str(child_win["cg_window_id"]), str(child_path)],
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            cdims = png_dimensions(child_path) if cproc.returncode == 0 else None
            if cproc.returncode == 0 and cdims:
                result["child_path"] = str(child_path)
                result["child_width"] = cdims[0]
                result["child_height"] = cdims[1]
    return result


def write_fixtures(fixtures_dir: Path) -> None:
    """Create deterministic Markdown and Org test fixtures outside /tmp."""
    fixtures_dir.mkdir(parents=True, exist_ok=True)
    (fixtures_dir / "smoke.md").write_text(SMOKE_MD_FIXTURE, encoding="utf-8")
    (fixtures_dir / "smoke.org").write_text(SMOKE_ORG_FIXTURE, encoding="utf-8")


### Report Generation (JSON + Markdown + HTML Visual Gallery)


def generate_reports(run_dir: Path, report: dict) -> tuple[Path, Path, Path]:
    """Write report.json, report.md and visual report.html into RUN_DIR."""
    json_path = run_dir / "report.json"
    md_path = run_dir / "report.md"
    html_path = run_dir / "report.html"

    json_path.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    # Markdown report
    lines = [
        "# ETAF Clean-Install & GUI Verification Report",
        "",
        f"- **Timestamp**: `{report['timestamp']}`",
        f"- **Archive source**: `{report['source']}` (`{report['archive_url']}`)",
        f"- **Suite**: `{report['suite']}` ({len(report['targets'])} target(s))",
        f"- **Overall**: `{'PASS' if report['ok'] else 'FAIL'}` ({report['elapsed_seconds']}s)",
        "",
    ]

    dep_static = report.get("static_deps")
    if dep_static:
        lines.append("## 1. Static Dependency & Archive Capability Audit")
        lines.append("")
        lines.append(
            f"- Result: **{'PASS' if dep_static['ok'] else 'FAIL'}** "
            f"(errors={len(dep_static['errors'])}, warnings={len(dep_static['warnings'])})"
        )
        if dep_static["errors"]:
            lines.append("")
            for err in dep_static["errors"]:
                lines.append(f"  - ERROR: `{err}`")
        if dep_static["warnings"]:
            lines.append("")
            lines.append(f"- Stale/advisory pins ({len(dep_static['warnings'])}):")
            for w in dep_static["warnings"][:20]:
                lines.append(f"  - WARN: `{w}`")
        lines.append("")

    iso = report.get("isolated_deps")
    if iso:
        lines.append("## 2. Isolated Per-Target Clean Installation")
        lines.append("")
        lines.append(
            f"- Result: **{'PASS' if iso['ok'] else 'FAIL'}** "
            f"({iso['passed']}/{iso['total']} passed)"
        )
        lines.append("")
        lines.append("| Target | Status | Time | Detail |")
        lines.append("| --- | --- | --- | --- |")
        for item in iso["results"]:
            detail = (
                f"{len(item.get('packages') or [])} pkgs"
                if item["status"] == "ok"
                else (item.get("error") or "").splitlines()[0][:120]
            )
            lines.append(
                f"| `{item['target']}` | {item['status'].upper()} | {item['seconds']:.1f}s | {detail} |"
            )
        lines.append("")

    gui_inst = report.get("gui_install")
    if gui_inst:
        lines.append("## 3. Clean GUI Suite Installation (`etaf-install-ensure`)")
        lines.append("")
        lines.append(
            f"- Result: **{'PASS' if gui_inst['ok'] else 'FAIL'}** "
            f"(installed={gui_inst.get('installed_count', 0)}, "
            f"native_ok={len(gui_inst.get('native_installed') or [])}, "
            f"native_failed={len(gui_inst.get('native_failed') or [])}, "
            f"compile_diagnostics={len(gui_inst.get('etaf_diagnostics') or [])}, "
            f"private_leaks={len(gui_inst.get('private_command_leaks') or [])})"
        )
        if gui_inst.get("install_errors"):
            for err in gui_inst["install_errors"]:
                lines.append(f"  - INSTALL ERROR: `{err}`")
        if gui_inst.get("native_failed"):
            for nf in gui_inst["native_failed"]:
                lines.append(f"  - NATIVE FAILED: `{nf}`")
        if gui_inst.get("etaf_diagnostics"):
            for diag in gui_inst["etaf_diagnostics"][:15]:
                lines.append(f"  - DIAGNOSTIC: `{diag}`")
        if gui_inst.get("private_command_leaks"):
            lines.append(f"  - LEAKED COMMANDS: `{', '.join(gui_inst['private_command_leaks'])}`")
        if gui_inst.get("manage_screenshot", {}).get("ok"):
            lines.append(f"- Manager screenshot: `{gui_inst['manage_screenshot']['path']}`")
        lines.append("")

    gui_smoke = report.get("gui_smoke")
    if gui_smoke:
        lines.append("## 4. Cold-Start Autoload, Functional Smoke & Screenshots")
        lines.append("")
        lines.append(
            f"- Cold autoload sweep: **{'PASS' if gui_smoke['autoload_ok'] else 'FAIL'}**"
        )
        lines.append(
            f"- GUI smoke: **{'PASS' if gui_smoke['ok'] else 'FAIL'}** "
            f"(passed={gui_smoke['passed']}, skipped={gui_smoke['skipped']}, failed={gui_smoke['failed']})"
        )
        lines.append("")
        lines.append("| Target | Autoload | Open/Smoke | Close | Size | Screenshot | Notes / Error |")
        lines.append("| --- | --- | --- | --- | --- | --- | --- |")
        autoload_map = {a["target"]: a for a in gui_smoke.get("autoload_sweep") or []}
        for item in gui_smoke.get("targets") or []:
            t = item["target"]
            al = autoload_map.get(t, {})
            al_str = "OK" if al.get("ok", True) else f"FAIL ({','.join(al.get('missing') or [])})"
            close_res = item.get("close") or {}
            close_str = (close_res.get("status") or "-").upper()
            shot = item.get("screenshot") or {}
            shot_str = Path(shot["path"]).name if shot.get("ok") else "-"
            detail = item.get("error") or item.get("skipped_reason") or "; ".join(item.get("notes") or [])
            detail = detail.replace("|", "\\|")[:140]
            lines.append(
                f"| `{t}` | {al_str} | {item['status'].upper()} | {close_str} | "
                f"{item.get('buffer_size', 0)} | `{shot_str}` | {detail} |"
            )
        lines.append("")

    md_path.write_text("\n".join(lines) + "\n", encoding="utf-8")

    # Visual HTML Gallery
    cards = []
    if gui_inst and (gui_inst.get("manage_screenshot") or {}).get("ok"):
        rel = os.path.relpath(gui_inst["manage_screenshot"]["path"], run_dir)
        cards.append(
            f"""<article class="card {'ok' if gui_inst['ok'] else 'fail'}">
  <header><span class="name">etaf-install-manage</span><span class="badge {'ok' if gui_inst['ok'] else 'fail'}">{'PASS' if gui_inst['ok'] else 'FAIL'}</span></header>
  <a href="{html_mod.escape(rel)}" target="_blank"><img src="{html_mod.escape(rel)}" alt="etaf-install-manage"></a>
  <p class="meta">Installed {gui_inst.get('installed_count', 0)} packages · Native ok: {len(gui_inst.get('native_installed') or [])}</p>
</article>"""
        )
    if gui_smoke:
        for item in gui_smoke.get("targets") or []:
            st = item["status"]
            badge_cls = "ok" if st == "ok" else ("skip" if st == "skipped" else "fail")
            shot = item.get("screenshot") or {}
            img_html = ""
            if shot.get("ok"):
                rel = os.path.relpath(shot["path"], run_dir)
                img_html = f'<a href="{html_mod.escape(rel)}" target="_blank"><img src="{html_mod.escape(rel)}" alt="{html_mod.escape(item["target"])}"></a>'
                if shot.get("child_path"):
                    crel = os.path.relpath(shot["child_path"], run_dir)
                    img_html += f'<a href="{html_mod.escape(crel)}" target="_blank"><img class="child" src="{html_mod.escape(crel)}" alt="{html_mod.escape(item["target"])} panel"></a>'
            else:
                img_html = '<div class="noshot">No screenshot</div>'
            note_text = item.get("error") or item.get("skipped_reason") or " · ".join(item.get("notes") or [])
            cards.append(
                f"""<article class="card {badge_cls}">
  <header><span class="name">{html_mod.escape(item['target'])}</span><span class="badge {badge_cls}">{st.upper()}</span></header>
  {img_html}
  <p class="meta">{html_mod.escape(note_text)}</p>
</article>"""
            )

    html_doc = f"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<title>ETAF Clean-Install Verification ({html_mod.escape(report['timestamp'])})</title>
<style>
  :root {{ --bg:#0d1117; --card:#161b22; --border:#30363d; --fg:#e6edf3; --muted:#8b949e; --ok:#2ea043; --fail:#f85149; --skip:#d29922; }}
  body {{ margin:0; padding:28px 32px; background:var(--bg); color:var(--fg); font-family:"PragmataPro","LXGW WenKai","霞鹜文楷","PingFang SC",sans-serif; font-size:16px; line-height:1.5; }}
  h1 {{ margin:0 0 8px; font-size:24px; }}
  .summary {{ color:var(--muted); margin-bottom:24px; }}
  .grid {{ display:grid; grid-template-columns:repeat(auto-fill, minmax(420px, 1fr)); gap:18px; }}
  .card {{ background:var(--card); border:1px solid var(--border); border-radius:10px; overflow:hidden; display:flex; flex-direction:column; }}
  .card.fail {{ border-color:var(--fail); }}
  .card header {{ display:flex; justify-content:space-between; align-items:center; padding:10px 14px; border-bottom:1px solid var(--border); font-family:"PragmataPro","LXGW WenKai Mono","霞鹜文楷等宽",ui-monospace,monospace; }}
  .badge {{ padding:2px 8px; border-radius:999px; font-size:13px; font-weight:700; }}
  .badge.ok {{ background:rgba(46,160,67,.2); color:#56d364; }}
  .badge.fail {{ background:rgba(248,81,73,.2); color:#ff7b72; }}
  .badge.skip {{ background:rgba(210,153,34,.2); color:#e3b341; }}
  .card img {{ width:100%; height:auto; display:block; background:#000; }}
  .card img.child {{ border-top:1px dashed var(--border); max-height:260px; object-fit:contain; }}
  .noshot {{ padding:48px 16px; text-align:center; color:var(--muted); background:#090c10; }}
  .meta {{ margin:0; padding:10px 14px; font-size:14px; color:var(--muted); word-break:break-word; }}
</style>
</head>
<body>
  <h1>ETAF Clean-Install &amp; GUI Verification — {'PASS' if report['ok'] else 'FAIL'}</h1>
  <div class="summary">Source: {html_mod.escape(report['archive_url'])} · Suite: {html_mod.escape(report['suite'])} ({len(report['targets'])} targets) · Elapsed: {report['elapsed_seconds']}s</div>
  <section class="grid">
    {''.join(cards)}
  </section>
</body>
</html>
"""
    html_path.write_text(html_doc, encoding="utf-8")
    return json_path, md_path, html_path


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument(
        "--source",
        default="live",
        help="Archive source: live (https://etaf.top/packages/), dev (working tree), sealed (@-), or local dir / HTTPS URL",
    )
    parser.add_argument(
        "--suite",
        default="daily",
        help="Preset target suite: daily (default), core, apps, games, or all",
    )
    parser.add_argument(
        "--target",
        action="append",
        help="Explicit target package(s) to verify (repeatable; overrides --suite)",
    )
    parser.add_argument(
        "--list-suites",
        action="store_true",
        help="Print built-in suites and exit",
    )
    parser.add_argument(
        "--deps-mode",
        choices=("full", "static", "skip"),
        default="full",
        help="Dependency verification mode: full (static + isolated per-target install), static, or skip (default: full)",
    )
    parser.add_argument(
        "--no-gui",
        action="store_true",
        help="Skip GUI installation, functional smoke and screenshot phases",
    )
    parser.add_argument(
        "--no-screenshots",
        action="store_true",
        help="Run GUI functional smoke without capturing window screenshots",
    )
    parser.add_argument(
        "--standard-archives",
        default="auto",
        help="External ELPA source: auto (cached snapshot, default), live (real GNU/NonGNU/MELPA), or directory path",
    )
    parser.add_argument(
        "--refresh-standard-archives",
        action="store_true",
        help="Refresh cached GNU/NonGNU/MELPA snapshot before running",
    )
    parser.add_argument(
        "--native-url",
        default=None,
        help="Optional override HTTPS URL or local directory for prebuilt native binaries "
        "(by default each package's native/manifest.json URLs are used verbatim)",
    )
    parser.add_argument(
        "--offline-native",
        action="store_true",
        help="Disable prebuilt native module downloads during verification",
    )
    parser.add_argument(
        "--reuse-native-cache",
        action="store_true",
        help="Reuse ~/.cache/emacs-taf/native instead of fresh-downloading native modules",
    )
    parser.add_argument(
        "--emacs",
        default="emacs",
        help="Batch Emacs binary for isolated dependency checks (default: emacs)",
    )
    parser.add_argument(
        "--emacs-app",
        type=Path,
        default=DEFAULT_EMACS_APP,
        help=f"macOS Emacs.app bundle for GUI checks (default: {DEFAULT_EMACS_APP})",
    )
    parser.add_argument(
        "--jobs",
        type=int,
        default=min(os.cpu_count() or 4, 8),
        help="Parallelism for isolated per-target dependency installs",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=None,
        help="Directory to write report.json, report.md, report.html and screenshots/",
    )
    parser.add_argument(
        "--keep-profile",
        action="store_true",
        help="Keep disposable Emacs profile after verification for debugging",
    )
    args = parser.parse_args()

    if args.list_suites:
        for name, members in SUITES.items():
            print(f"{name:<8} ({len(members):2d}): {', '.join(members)}")
        print(f"{'all':<8} (release-dependencies.json targets)")
        return 0

    pr = pkg_release()
    targets = resolve_targets(args.suite, args.target)
    started = time.monotonic()
    timestamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    run_dir = (args.output_dir or (DEFAULT_OUTPUT_ROOT / timestamp)).resolve()
    run_dir.mkdir(parents=True, exist_ok=True)
    screenshots_dir = run_dir / "screenshots"
    fixtures_dir = run_dir / "fixtures"
    write_fixtures(fixtures_dir)

    # Resolve standard archives (GNU / NonGNU / MELPA).
    standard_archives_dir: Path | None = None
    if args.standard_archives == "live":
        standard_archives_dir = None
    elif args.standard_archives == "auto":
        standard_archives_dir = pr.standard_snapshot(None, args.emacs, args.refresh_standard_archives)
    else:
        standard_archives_dir = Path(args.standard_archives).resolve()
        pr.verify_standard_archives(standard_archives_dir)

    # Resolve ETAF archive source.
    temp_archive_dir: Path | None = None
    mirror_dir: Path | None = None
    if args.source == "live":
        archive_url = DEFAULT_LIVE_URL
    elif args.source == "dev":
        temp_archive_dir = run_dir / "dev-archive"
        print(f"Building dev trial archive from working tree -> {temp_archive_dir}", flush=True)
        build_dev_archive(temp_archive_dir)
        archive_url = str(temp_archive_dir.resolve()) + "/"
    elif args.source == "sealed":
        temp_archive_dir = run_dir / "sealed-archive"
        print(f"Building sealed archive from @- -> {temp_archive_dir}", flush=True)
        pr.build(temp_archive_dir)
        archive_url = str(temp_archive_dir.resolve()) + "/"
    elif args.source.startswith(("https://", "http://")):
        archive_url = args.source.rstrip("/") + "/"
    else:
        local_arch = Path(args.source).resolve()
        package_archive.verify(local_arch)
        archive_url = str(local_arch) + "/"

    print(
        f"ETAF Clean-Install Verification | source={args.source} ({archive_url}) | "
        f"targets={len(targets)} | out={run_dir}",
        flush=True,
    )

    manifest = fetch_archive_manifest(archive_url)
    etaf_names = sorted(item["name"] for item in manifest.get("packages") or [])

    report: dict = {
        "schema": 1,
        "timestamp": timestamp,
        "source": args.source,
        "archive_url": archive_url,
        "suite": "custom" if args.target else args.suite,
        "targets": targets,
        "output_dir": str(run_dir),
        "static_deps": None,
        "isolated_deps": None,
        "gui_install": None,
        "gui_smoke": None,
        "ok": True,
    }

    # Layer 1A: Static dependency & archive capability audit
    if args.deps_mode in ("static", "full"):
        print("\n[Phase 1A] Static dependency closure & archive capability audit...", flush=True)
        static_res = audit_archive_dependencies(manifest, targets, standard_archives_dir)
        report["static_deps"] = static_res
        print(
            f"  static audit: {'PASS' if static_res['ok'] else 'FAIL'} "
            f"(errors={len(static_res['errors'])}, warnings={len(static_res['warnings'])})",
            flush=True,
        )
        for err in static_res["errors"]:
            print(f"    ERROR: {err}", flush=True)
        if not static_res["ok"]:
            report["ok"] = False

    # Layer 1B: Isolated per-target clean batch installation
    if args.deps_mode == "full":
        print(
            f"\n[Phase 1B] Isolated per-target clean installation ({len(targets)} targets, jobs={args.jobs})...",
            flush=True,
        )
        if archive_url.startswith(("https://", "http://")):
            mirror_dir = Path(tempfile.mkdtemp(prefix="etaf-live-mirror-"))
            print(f"  Mirroring live archive once with SHA-256 verification...", flush=True)
            mirror_remote_archive(archive_url, mirror_dir)
            batch_archive_dir = mirror_dir
        else:
            batch_archive_dir = Path(archive_url.rstrip("/")).resolve()
        try:
            iso_res = run_isolated_dep_checks(
                batch_archive_dir,
                args.emacs,
                targets,
                etaf_names,
                standard_archives_dir,
                args.jobs,
                run_dir / "logs",
            )
            report["isolated_deps"] = iso_res
            if not iso_res["ok"]:
                report["ok"] = False
        finally:
            if mirror_dir and mirror_dir.exists():
                shutil.rmtree(mirror_dir, ignore_errors=True)

    # Layer 2: Clean GUI Install (Process #1) + Cold-Start Functional Smoke & Screenshots (Process #2)
    if not args.no_gui:
        # Use /private/tmp for the disposable profile to keep paths short and symlink-free.
        profile_dir = Path(tempfile.mkdtemp(prefix="etaf-gv-", dir="/private/tmp")).resolve()
        native_dir = (
            (Path.home() / ".cache" / "emacs-taf" / "native").resolve()
            if args.reuse_native_cache
            else (profile_dir / "native-cache").resolve()
        )
        native_dir.mkdir(parents=True, exist_ok=True)
        state_dir = (profile_dir / "runtime-state").resolve()
        state_dir.mkdir(parents=True, exist_ok=True)
        run_tag = f"{os.getpid()}-{int(time.time()) % 100000}"

        # Preserve each package's native/manifest.json URLs unless --native-url
        # was explicitly requested; local/dev archives invoke `etaf-install-native'
        # directly when fetch_native is enabled.
        effective_native_url = args.native_url
        fetch_native = not args.offline_native

        std_ctx = (
            pr.serve_standard_archives(standard_archives_dir)
            if standard_archives_dir
            else contextlib.nullcontext(None)
        )
        try:
            with std_ctx as standard_base:
                # Process #1: Clean GUI install
                print("\n[Phase 2A] Clean GUI Emacs install (`etaf-install-ensure` + auto-native)...", flush=True)
                srv_install = f"etaf-gv-inst-{run_tag}"
                p1_info = launch_clean_gui_emacs(
                    phase="install",
                    server_name=srv_install,
                    profile_dir=profile_dir,
                    native_dir=native_dir,
                    fixtures_dir=fixtures_dir,
                    state_dir=state_dir,
                    archive_url=archive_url,
                    standard_base=standard_base,
                    native_url=effective_native_url,
                    fetch_native=fetch_native,
                    targets=["etaf-install", *targets],
                    emacs_app=args.emacs_app,
                )
                p1_pid = p1_info.get("pid")
                try:
                    inst_res = emacsclient_json(srv_install, "(etaf-verify-run-install)", timeout=900)
                    assert isinstance(inst_res, dict)
                    compile_text = (inst_res.get("compile_log") or "") + "\n" + (inst_res.get("warnings_log") or "")
                    etaf_diags = scan_gui_compile_diagnostics(compile_text, etaf_names)
                    inst_res["etaf_diagnostics"] = etaf_diags
                    inst_res["ok"] = (
                        inst_res.get("status") == "ok"
                        and not etaf_diags
                        and not inst_res.get("native_failed")
                    )
                    if not args.no_screenshots and p1_pid:
                        time.sleep(0.4)
                        inst_res["manage_screenshot"] = capture_window_macos(
                            int(p1_pid), screenshots_dir / "00-etaf-install-manage.png"
                        )
                    report["gui_install"] = inst_res
                    print(
                        f"  GUI install: {'PASS' if inst_res['ok'] else 'FAIL'} "
                        f"({inst_res.get('installed_count', 0)} pkgs, "
                        f"native_ok={len(inst_res.get('native_installed') or [])}, "
                        f"native_fail={len(inst_res.get('native_failed') or [])}, "
                        f"diags={len(etaf_diags)}, "
                        f"leaks={len(inst_res.get('private_command_leaks') or [])})",
                        flush=True,
                    )
                    if not inst_res["ok"]:
                        report["ok"] = False
                finally:
                    stop_gui_emacs(srv_install, p1_pid)

                # Process #2: Fresh cold-start GUI Emacs against the installed ELPA
                print("\n[Phase 2B] Cold-start GUI autoload sweep, functional smoke & screenshots...", flush=True)
                srv_cold = f"etaf-gv-cold-{run_tag}"

                def _start_cold():
                    return launch_clean_gui_emacs(
                        phase="cold",
                        server_name=srv_cold,
                        profile_dir=profile_dir,
                        native_dir=native_dir,
                        fixtures_dir=fixtures_dir,
                        state_dir=state_dir,
                        archive_url=archive_url,
                        standard_base=standard_base,
                        native_url=effective_native_url,
                        fetch_native=fetch_native,
                        targets=["etaf-install", *targets],
                        emacs_app=args.emacs_app,
                    )

                p2_info = _start_cold()
                p2_pid = p2_info.get("pid")
                try:
                    autoload_sweep = emacsclient_json(
                        srv_cold, "(etaf-verify-cold-autoload-sweep)", timeout=30
                    )
                    assert isinstance(autoload_sweep, list)
                    autoload_ok = all(item.get("ok") for item in autoload_sweep)
                    print(
                        f"  Cold autoload sweep: {'PASS' if autoload_ok else 'FAIL'} "
                        f"({sum(1 for a in autoload_sweep if a.get('ok'))}/{len(autoload_sweep)})",
                        flush=True,
                    )
                    for al in autoload_sweep:
                        if not al.get("ok"):
                            print(
                                f"    AUTOLOAD FAIL {al['target']}: cold={al.get('cold')} "
                                f"missing={al.get('missing')} non_interactive={al.get('non_interactive')}",
                                flush=True,
                            )

                    smoke_results = []
                    for idx, target in enumerate(targets, 1):
                        shot_file = screenshots_dir / f"{idx:02d}-{target}.png"
                        try:
                            res = emacsclient_json(
                                srv_cold,
                                f"(etaf-verify-open-target {json.dumps(target)})",
                                timeout=60,
                            )
                            assert isinstance(res, dict)
                        except Exception as exc:
                            res = {
                                "target": target,
                                "status": "failed",
                                "seconds": 0,
                                "error": f"open/eval failed: {exc}",
                                "notes": [],
                            }
                            # Restart cold Emacs in case the hung command wedged the command loop.
                            stop_gui_emacs(srv_cold, p2_pid)
                            p2_info = _start_cold()
                            p2_pid = p2_info.get("pid")
                            smoke_results.append(res)
                            print(f"  [gui {idx:2d}/{len(targets):2d}] {target:<18} FAIL — {res['error']}", flush=True)
                            continue

                        if not args.no_screenshots and res.get("status") != "skipped" and p2_pid:
                            time.sleep(0.35)
                            res["screenshot"] = capture_window_macos(
                                int(p2_pid),
                                shot_file,
                                capture_child=bool(res.get("has_child_frame")),
                            )

                        try:
                            close_res = emacsclient_json(
                                srv_cold,
                                f"(etaf-verify-close-target {json.dumps(target)})",
                                timeout=25,
                            )
                            res["close"] = close_res
                            if isinstance(close_res, dict) and close_res.get("status") != "ok":
                                if res["status"] == "ok":
                                    res["status"] = "failed"
                                    res["error"] = f"close failed: {close_res.get('error') or close_res.get('warnings')}"
                        except Exception as exc:
                            res["close"] = {"status": "failed", "error": str(exc)}
                            if res["status"] == "ok":
                                res["status"] = "failed"
                                res["error"] = f"close eval failed: {exc}"
                            stop_gui_emacs(srv_cold, p2_pid)
                            p2_info = _start_cold()
                            p2_pid = p2_info.get("pid")

                        smoke_results.append(res)
                        mark = {"ok": "PASS", "skipped": "SKIP"}.get(res["status"], "FAIL")
                        extra = ""
                        if res["status"] == "failed":
                            extra = f" — {res.get('error')}"
                        elif res["status"] == "skipped":
                            extra = f" — {res.get('skipped_reason')}"
                        elif res.get("notes"):
                            extra = f" — {res['notes'][0]}"
                        print(
                            f"  [gui {idx:2d}/{len(targets):2d}] {target:<18} {mark} "
                            f"({res.get('seconds', 0) / 1000:.1f}s){extra}",
                            flush=True,
                        )

                    passed_n = sum(1 for r in smoke_results if r["status"] == "ok")
                    skipped_n = sum(1 for r in smoke_results if r["status"] == "skipped")
                    failed_n = sum(1 for r in smoke_results if r["status"] not in ("ok", "skipped"))
                    gui_ok = autoload_ok and failed_n == 0
                    report["gui_smoke"] = {
                        "ok": gui_ok,
                        "autoload_ok": autoload_ok,
                        "autoload_sweep": autoload_sweep,
                        "passed": passed_n,
                        "skipped": skipped_n,
                        "failed": failed_n,
                        "targets": smoke_results,
                    }
                    if not gui_ok:
                        report["ok"] = False
                finally:
                    stop_gui_emacs(srv_cold, p2_pid)
        finally:
            kill_profile_gpg_agent(profile_dir)
            if args.keep_profile:
                print(f"Kept disposable profile: {profile_dir}", flush=True)
            else:
                shutil.rmtree(profile_dir, ignore_errors=True)

    report["elapsed_seconds"] = round(time.monotonic() - started, 1)
    json_path, md_path, html_path = generate_reports(run_dir, report)
    print(
        f"\nSummary: {'PASS' if report['ok'] else 'FAIL'} in {report['elapsed_seconds']}s\n"
        f"  report_md={md_path}\n"
        f"  report_html={html_path}\n"
        f"  report_json={json_path}\n"
        f"  screenshots={screenshots_dir}",
        flush=True,
    )
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("Interrupted", file=sys.stderr)
        sys.exit(130)
