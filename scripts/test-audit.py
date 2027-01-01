#!/usr/bin/env python3
"""Black-box test-quality audits for ETAF packages registered with tests/acceptance.json.

Two modes:
  leaks      Run each public acceptance scenario one by one in a single Emacs process,
             snapshotting buffers, live processes, and active/idle timers before and
             after each test to attribute resource leaks to the exact offending test.
  isolation  Run the full public acceptance suite across N independent Emacs processes
             in randomized order (deterministic seeds) to detect hidden order/state coupling.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import random
import re
import subprocess
import sys

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))
import workspace_layout  # noqa: E402


def load_manifest(pkg_root: Path):
    manifest, files, names = workspace_layout.load_acceptance_manifest(pkg_root)
    entries = list(pkg_root.glob("*.el"))
    if len(entries) != 1:
        raise ValueError(f"Expected exactly one root .el entry in {pkg_root}, found {len(entries)}")
    return manifest, entries[0], files, names


def base_emacs_args(pkg_root: Path, manifest: dict, entry: Path, files: list[str], emacs: str) -> list[str]:
    args = [emacs, "-Q", "--batch"]
    monorepo = workspace_layout.container_root(pkg_root)
    for raw in manifest.get("load_path", ["."]):
        resolved = pkg_root / raw
        if not resolved.exists() and monorepo is not None:
            parts = Path(raw).parts
            if len(parts) >= 2 and parts[0] == "..":
                candidate = workspace_layout.package_path(monorepo, parts[1]).joinpath(*parts[2:])
                if candidate.is_dir():
                    resolved = candidate
        args += ["-L", str(resolved)]
    args += [
        "--eval",
        "(progn (require 'ert) (require 'cl-lib) (setq load-prefer-newer t native-comp-jit-compilation nil ert-batch-print-level 4 ert-batch-print-length 12))",
        "-l", str(entry),
    ]
    for rel in files:
        args += ["-l", str(pkg_root / rel)]
    return args


LEAKS_HARNESS = r"""
(defun etaf-audit--timer-desc (tm)
  (let ((print-escape-newlines t)
        (print-circle t)
        (print-level 4)
        (print-length 12))
    (format "%S" (timer--function tm))))

(defun etaf-audit--ignored-p (name patterns)
  (cl-some (lambda (re) (string-match-p re name)) patterns))

(defun etaf-audit--run-leaks (names buf-ignore proc-ignore timer-ignore)
  (let ((leak-count 0)
        (fail-count 0)
        (skip-count 0)
        (pass-count 0))
    (dolist (name names)
      (let* ((test (ert-get-test name))
             (before-bufs (copy-sequence (buffer-list)))
             (before-procs (copy-sequence (process-list)))
             (before-timers (append timer-list timer-idle-list))
             (res (ert-run-test test))
             (after-bufs (cl-remove-if
                          (lambda (b)
                            (or (memq b before-bufs)
                                (not (buffer-live-p b))
                                (etaf-audit--ignored-p (buffer-name b) buf-ignore)))
                          (buffer-list)))
             (after-procs (cl-remove-if
                           (lambda (p)
                             (or (memq p before-procs)
                                 (not (process-live-p p))
                                 (etaf-audit--ignored-p (process-name p) proc-ignore)))
                           (process-list)))
             (after-timers (cl-remove-if
                            (lambda (tm)
                              (or (memq tm before-timers)
                                  (etaf-audit--ignored-p (etaf-audit--timer-desc tm) timer-ignore)))
                            (append timer-list timer-idle-list))))
        (cond
         ((ert-test-passed-p res) (cl-incf pass-count))
         ((ert-test-skipped-p res) (cl-incf skip-count))
         (t
          (cl-incf fail-count)
          (let ((print-escape-newlines t)
                (print-circle t)
                (print-level 4)
                (print-length 12))
            (princ (format "\nTEST-FAIL: %s (%S)\n" name
                           (if (ert-test-failed-p res)
                               (ert-test-failed-condition res)
                             res))))))
        (when after-bufs
          (cl-incf leak-count (length after-bufs))
          (let ((print-escape-newlines t) (print-circle t))
            (princ (format "\nLEAK [buffer] %s: %S\n" name (mapcar #'buffer-name after-bufs)))))
        (when after-procs
          (cl-incf leak-count (length after-procs))
          (let ((print-escape-newlines t) (print-circle t))
            (princ (format "\nLEAK [process] %s: %S\n" name (mapcar #'process-name after-procs)))))
        (when after-timers
          (cl-incf leak-count (length after-timers))
          (let ((print-escape-newlines t) (print-circle t))
            (princ (format "\nLEAK [timer] %s: %S\n" name (mapcar #'etaf-audit--timer-desc after-timers)))))))
    (princ (format "\nSUMMARY: total=%d passed=%d skipped=%d failed=%d leaks=%d\n"
                   (length names) pass-count skip-count fail-count leak-count))
    (kill-emacs (if (and (= fail-count 0) (= leak-count 0)) 0 1))))
"""


ISOLATION_HARNESS = r"""
(defun etaf-audit--run-order (names)
  (let ((pass-count 0)
        (skip-count 0)
        (fail-count 0))
    (dolist (name names)
      (let* ((test (ert-get-test name))
             (res (ert-run-test test)))
        (cond
         ((ert-test-passed-p res) (cl-incf pass-count))
         ((ert-test-skipped-p res) (cl-incf skip-count))
         (t
          (cl-incf fail-count)
          (let ((print-escape-newlines t)
                (print-circle t)
                (print-level 4)
                (print-length 12))
            (princ (format "ORDER-FAIL: %s (%S)\n" name
                           (if (ert-test-failed-p res)
                               (ert-test-failed-condition res)
                             res))))))))
    (princ (format "ROUND-SUMMARY: total=%d passed=%d skipped=%d failed=%d\n"
                   (length names) pass-count skip-count fail-count))
    (kill-emacs (if (= fail-count 0) 0 1))))
"""


def run_leaks(pkg_root: Path, emacs: str, timeout: int, strict_caches: bool, extra_buf_ignore: list[str], extra_proc_ignore: list[str], extra_timer_ignore: list[str], as_json: bool) -> int:
    manifest, entry, files, names = load_manifest(pkg_root)
    # Emacs core internal buffers and timers created lazily by Emacs itself.
    buf_ignore = [
        r"\`\*Messages\*\'\|\`\*scratch\*\'\|\`\*Warnings\*\'\|\`\*Native-compile-Log\*\'\|\` \*code-conversion-work\*\'\|\` \*work\*\'\|\` \*string-pixel-width\*\'",
    ]
    proc_ignore: list[str] = []
    timer_ignore = [r"\`undo-auto--boundary-timer\'"]
    if not strict_caches:
        # Process-wide intentional singletons shared across tests (QuickJS native wakeup pipe;
        # Emacs 29 `make-pipe-process :buffer nil` also allocates a buffer of the same name).
        proc_ignore.append(r"\`etaf-doc-typeset-native\'")
        buf_ignore.append(r"\`etaf-doc-typeset-native\'")
    buf_ignore.extend(extra_buf_ignore)
    proc_ignore.extend(extra_proc_ignore)
    timer_ignore.extend(extra_timer_ignore)

    el_names = " ".join(names)
    el_bufs = " ".join(json.dumps(p) for p in buf_ignore)
    el_procs = " ".join(json.dumps(p) for p in proc_ignore)
    el_timers = " ".join(json.dumps(p) for p in timer_ignore)
    eval_expr = f"(progn {LEAKS_HARNESS} (etaf-audit--run-leaks '({el_names}) '({el_bufs}) '({el_procs}) '({el_timers})))"

    cmd = base_emacs_args(pkg_root, manifest, entry, files, emacs) + ["--eval", eval_expr]
    res = subprocess.run(cmd, cwd=pkg_root, capture_output=True, text=True, timeout=timeout)
    lines = [ln for ln in res.stdout.splitlines() if ln.strip()]
    leaks = [ln for ln in lines if ln.startswith("LEAK ")]
    fails = [ln for ln in lines if ln.startswith("TEST-FAIL:")]
    summary = next((ln for ln in reversed(lines) if ln.startswith("SUMMARY:")), "")
    ok = res.returncode == 0
    if as_json:
        print(json.dumps({
            "ok": ok,
            "mode": "leaks",
            "package": str(pkg_root),
            "summary": summary,
            "leaks": leaks,
            "failures": fails,
            "stderr": res.stderr.strip() if not ok else "",
        }, ensure_ascii=False))
    else:
        for ln in fails + leaks:
            print(ln)
        if summary:
            print(summary)
        elif res.stderr.strip():
            print(res.stderr.strip(), file=sys.stderr)
    return 0 if ok else 1


def run_isolation(pkg_root: Path, emacs: str, timeout: int, rounds: int, seed: int, as_json: bool) -> int:
    manifest, entry, files, names = load_manifest(pkg_root)
    base_cmd = base_emacs_args(pkg_root, manifest, entry, files, emacs)
    round_reports = []
    overall_ok = True

    for r in range(rounds):
        round_seed = seed + r
        order = list(names)
        rng = random.Random(round_seed)
        rng.shuffle(order)
        el_names = " ".join(order)
        eval_expr = f"(progn {ISOLATION_HARNESS} (etaf-audit--run-order '({el_names})))"
        res = subprocess.run(base_cmd + ["--eval", eval_expr], cwd=pkg_root, capture_output=True, text=True, timeout=timeout)
        lines = [ln for ln in res.stdout.splitlines() if ln.strip()]
        fails = [ln for ln in lines if ln.startswith("ORDER-FAIL:")]
        summary = next((ln for ln in reversed(lines) if ln.startswith("ROUND-SUMMARY:")), "")
        ok = res.returncode == 0
        if not ok:
            overall_ok = False
        round_reports.append({
            "round": r + 1,
            "seed": round_seed,
            "ok": ok,
            "summary": summary,
            "failures": fails,
        })
        if not as_json:
            print(f"ROUND {r + 1}/{rounds} (seed={round_seed}): {'PASS' if ok else 'FAIL'} {summary}")
            for f in fails:
                print(f"  {f}")
            if not ok and not summary and res.stderr.strip():
                print(res.stderr.strip(), file=sys.stderr)

    if as_json:
        print(json.dumps({
            "ok": overall_ok,
            "mode": "isolation",
            "package": str(pkg_root),
            "rounds": round_reports,
        }, ensure_ascii=False))
    else:
        print(f"SUMMARY: rounds={rounds} passed={sum(1 for x in round_reports if x['ok'])} failed={sum(1 for x in round_reports if not x['ok'])}")
    return 0 if overall_ok else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("leaks", "isolation"))
    parser.add_argument("--root", type=Path, required=True, help="Package directory containing tests/acceptance.json")
    parser.add_argument("--emacs", default="emacs")
    parser.add_argument("--timeout", type=int, default=120)
    parser.add_argument("--rounds", type=int, default=3, help="Number of shuffled rounds for isolation mode")
    parser.add_argument("--seed", type=int, default=20261129, help="Base PRNG seed for isolation mode")
    parser.add_argument("--strict-caches", action="store_true", help="Do not exempt known process-wide singletons in leaks mode")
    parser.add_argument("--ignore-buffer", action="append", default=[], help="Extra buffer-name regexp to ignore in leaks mode")
    parser.add_argument("--ignore-process", action="append", default=[], help="Extra process-name regexp to ignore in leaks mode")
    parser.add_argument("--ignore-timer", action="append", default=[], help="Extra timer-function regexp to ignore in leaks mode")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    pkg_root = args.root.resolve()
    try:
        if args.mode == "leaks":
            return run_leaks(pkg_root, args.emacs, args.timeout, args.strict_caches, args.ignore_buffer, args.ignore_process, args.ignore_timer, args.json)
        return run_isolation(pkg_root, args.emacs, args.timeout, max(1, args.rounds), args.seed, args.json)
    except (FileNotFoundError, ValueError) as err:
        if args.json:
            print(json.dumps({"ok": False, "error": str(err)}, ensure_ascii=False))
        else:
            print(f"ERROR: {err}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
