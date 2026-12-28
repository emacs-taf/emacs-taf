#!/usr/bin/env python3
"""Fetch and verify pinned upstream vendor sources for `etaf-doc-typeset-native`.

The QuickJS C runtime, Pele Mermaid bundle and MathJax SVG bundle live outside
Git and are materialized deterministically into `native/vendor/` from
`vendor-lock.json` on build.  Downloads are cached under
`$ETAF_VENDOR_CACHE` or `~/.cache/emacs-taf/vendor` and verified by SHA-256.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parent
LOCK_FILE = ROOT / "vendor-lock.json"

MATHJAX_ENTRY = """\
import { mathjax } from './js/mathjax.js';
import { TeX } from './js/input/tex.js';
import { SVG } from './js/output/svg.js';
import { liteAdaptor } from './js/adaptors/liteAdaptor.js';
import { RegisterHTMLHandler } from './js/handlers/html.js';
import { AllPackages } from './js/input/tex/AllPackages.js';

const packages = AllPackages.filter((name) => name !== 'bussproofs');
const adaptor = liteAdaptor();
RegisterHTMLHandler(adaptor);
const tex = new TeX({ packages });
const svg = new SVG({ fontCache: 'none' });
const doc = mathjax.document('', { InputJax: tex, OutputJax: svg });

globalThis.__etafMdMathJaxSvg = function(source, display) {
  const node = doc.convert(String(source || ''), { display: !!display });
  return adaptor.innerHTML(node);
};
"""


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def cache_dir() -> Path:
    override = os.environ.get("ETAF_VENDOR_CACHE")
    if override:
        return Path(override).expanduser()
    xdg = os.environ.get("XDG_CACHE_HOME")
    base = Path(xdg).expanduser() if xdg else Path.home() / ".cache"
    return base / "emacs-taf" / "vendor"


def download(url: str, dest: Path, expected_sha256: str | None = None) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.is_file():
        if not expected_sha256 or sha256_file(dest) == expected_sha256:
            return dest
        dest.unlink()
    tmp = dest.with_suffix(dest.suffix + ".part")
    req = urllib.request.Request(url, headers={"User-Agent": "etaf-doc-fetch-vendor/1"})
    with urllib.request.urlopen(req, timeout=120) as resp, tmp.open("wb") as out:
        shutil.copyfileobj(resp, out)
    actual = sha256_file(tmp)
    if expected_sha256 and actual != expected_sha256:
        tmp.unlink(missing_ok=True)
        raise RuntimeError(f"SHA-256 mismatch for {url}: got {actual}, expected {expected_sha256}")
    tmp.replace(dest)
    return dest


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def safe_extractall(tf: tarfile.TarFile, dest: Path) -> None:
    """Extract tar archive safely, using Python 3.12+ data filter when available."""
    if hasattr(tarfile, "data_filter"):
        tf.extractall(dest, filter="data")
        return
    dest_resolved = dest.resolve()
    members = tf.getmembers()
    for member in members:
        if member.isdev() or member.issym() or member.islnk():
            raise RuntimeError(f"Refusing unsafe tar member: {member.name}")
        target = (dest_resolved / member.name).resolve()
        if dest_resolved != target and dest_resolved not in target.parents:
            raise RuntimeError(f"Refusing tar path traversal member: {member.name}")
    tf.extractall(dest, members=members)


def _validate_archive_entry(label: str, entry: object, archive_filename, cache: Path) -> list[str]:
    errors = []
    if not isinstance(entry, dict):
        return [f"vendor-lock.json: missing dependency {label}"]
    if not entry.get("url", "").startswith("https://"):
        errors.append(f"vendor-lock.json: {label}: url must use HTTPS")
    if not entry.get("version"):
        errors.append(f"vendor-lock.json: {label}: missing version")
    expected_arch = entry.get("archive_sha256")
    if expected_arch and entry.get("version"):
        cached_arch = cache / archive_filename(entry)
        if cached_arch.is_file():
            actual_arch = sha256_file(cached_arch)
            if actual_arch != expected_arch:
                errors.append(
                    f"{cached_arch}: SHA-256 mismatch (got {actual_arch}, expected {expected_arch})"
                )
    return errors


def validate_lock(lock: dict, *, check_outputs: bool = True) -> list[str]:
    errors = []
    if lock.get("schema") != 1:
        errors.append("vendor-lock.json: expected schema 1")
    deps = lock.get("dependencies")
    if not isinstance(deps, dict):
        return errors + ["vendor-lock.json: missing dependencies object"]
    cache = cache_dir()
    archive_names = {
        "pele": lambda e: f"pele-{e['version']}.tgz",
        "quickjs": lambda e: f"quickjs-{e['version']}.tar.gz",
        "mathjax": lambda e: f"mathjax-full-{e['version']}.tgz",
    }
    for name in ("pele", "quickjs", "mathjax"):
        entry = deps.get(name)
        errors.extend(_validate_archive_entry(name, entry, archive_names[name], cache))
        if not isinstance(entry, dict):
            continue
        for sub_name, sub_entry in (entry.get("bundled_dependencies") or {}).items():
            errors.extend(
                _validate_archive_entry(
                    f"{name}.{sub_name}",
                    sub_entry,
                    lambda e, sn=sub_name: f"{sn}-{e['version']}.tgz",
                    cache,
                )
            )
        if check_outputs:
            for out_rel, expected in (entry.get("outputs_sha256") or {}).items():
                out_path = ROOT / out_rel
                if out_path.is_file():
                    actual = sha256_file(out_path)
                    if actual != expected:
                        errors.append(f"{out_rel}: SHA-256 mismatch (got {actual}, expected {expected})")
    return errors


def _resolve_esbuild_cmd(esbuild_ver: str) -> list[str]:
    """Return an OS-portable argv invoking pinned esbuild (Windows `.CMD` safe)."""
    esbuild_bin = shutil.which("esbuild")
    if esbuild_bin:
        try:
            probe = subprocess.run(
                [esbuild_bin, "--version"],
                capture_output=True, text=True, timeout=15,
            )
            if probe.returncode == 0 and probe.stdout.strip() == esbuild_ver:
                return [esbuild_bin]
        except (OSError, subprocess.SubprocessError):
            pass
    npx_bin = shutil.which("npx")
    if npx_bin:
        return [npx_bin, "--yes", f"esbuild@{esbuild_ver}"]
    raise RuntimeError(
        "Building vendor/mathjax/mathjax-tex-svg.global.js requires `esbuild` or `npx` on PATH"
    )


def materialize_pele(entry: dict, cache: Path) -> None:
    outputs = entry.get("outputs_sha256") or {}
    extract_paths = [ROOT / rel for rel in entry["extract"].values()]
    if (all(p.is_file() for p in extract_paths)
            and outputs
            and all((ROOT / rel).is_file() and sha256_file(ROOT / rel) == expected
                    for rel, expected in outputs.items())):
        return
    archive = download(entry["url"], cache / f"pele-{entry['version']}.tgz",
                       entry.get("archive_sha256"))
    with tarfile.open(archive, "r:gz") as tf:
        for member_name, dest_rel in entry["extract"].items():
            dest = ROOT / dest_rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            member = tf.extractfile(member_name)
            if member is None:
                raise RuntimeError(f"Missing {member_name} in {archive}")
            dest.write_bytes(member.read())
    for out_rel, expected in outputs.items():
        actual = sha256_file(ROOT / out_rel)
        if actual != expected:
            raise RuntimeError(f"{out_rel} SHA-256 mismatch: {actual} != {expected}")


def materialize_quickjs(entry: dict, cache: Path) -> None:
    dest_dir = ROOT / entry["dest_dir"]
    archive = download(entry["url"], cache / f"quickjs-{entry['version']}.tar.gz",
                       entry.get("archive_sha256"))
    prefix = entry["strip_prefix"]
    dest_dir.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive, "r:gz") as tf:
        for fname in entry["files"]:
            member = tf.extractfile(prefix + fname)
            if member is None:
                raise RuntimeError(f"Missing {prefix + fname} in {archive}")
            data = member.read()
            out_path = dest_dir / fname
            if not out_path.is_file() or sha256_file(out_path) != sha256_bytes(data):
                out_path.write_bytes(data)


def materialize_mathjax(entry: dict, cache: Path) -> None:
    target = ROOT / "vendor/mathjax/mathjax-tex-svg.global.js"
    expected = (entry.get("outputs_sha256") or {}).get("vendor/mathjax/mathjax-tex-svg.global.js")
    if target.is_file() and expected and sha256_file(target) == expected:
        return
    archive = download(entry["url"], cache / f"mathjax-full-{entry['version']}.tgz",
                       entry.get("archive_sha256"))
    esbuild_ver = entry.get("esbuild_version", "0.25.0")
    esbuild_cmd = _resolve_esbuild_cmd(esbuild_ver)
    bundled_archives: dict[str, tuple[dict, Path]] = {}
    for dep_name, dep_entry in (entry.get("bundled_dependencies") or {}).items():
        dep_arch = download(
            dep_entry["url"],
            cache / f"{dep_name}-{dep_entry['version']}.tgz",
            dep_entry.get("archive_sha256"),
        )
        bundled_archives[dep_name] = (dep_entry, dep_arch)
    with tempfile.TemporaryDirectory(prefix="etaf-mathjax-") as tmp:
        work = Path(tmp)
        with tarfile.open(archive, "r:gz") as tf:
            safe_extractall(tf, work)
        pkg_dir = work / "package"
        target.parent.mkdir(parents=True, exist_ok=True)
        for dep_name, (_dep_entry, dep_arch) in bundled_archives.items():
            dep_work = work / f"dep-{dep_name}"
            with tarfile.open(dep_arch, "r:gz") as tf:
                safe_extractall(tf, dep_work)
            dep_pkg = dep_work / "package"
            dest_mod = pkg_dir / "node_modules" / dep_name
            dest_mod.parent.mkdir(parents=True, exist_ok=True)
            shutil.move(str(dep_pkg), str(dest_mod))
            for lic in ("LICENSE", "LICENSE.txt"):
                lic_src = dest_mod / lic
                if lic_src.is_file():
                    shutil.copy2(lic_src, target.parent / f"LICENSE.{dep_name}")
                    break
        entry_file = pkg_dir / "_etaf_entry.mjs"
        with entry_file.open("w", encoding="utf-8", newline="\n") as fh:
            fh.write(MATHJAX_ENTRY)
        for meta in ("LICENSE", "package.json"):
            src = pkg_dir / meta
            if src.is_file():
                shutil.copy2(src, target.parent / meta)
        cmd = esbuild_cmd + [
            "_etaf_entry.mjs",
            "--bundle",
            "--format=iife",
            "--platform=neutral",
            "--target=es2020",
            "--minify",
            "--outfile=_etaf_bundle.js",
        ]
        subprocess.run(cmd, cwd=pkg_dir, check=True)
        bundle_bytes = (pkg_dir / "_etaf_bundle.js").read_bytes().replace(b"\r\n", b"\n")
    if expected:
        actual = sha256_bytes(bundle_bytes)
        if actual != expected:
            raise RuntimeError(
                f"mathjax-tex-svg.global.js SHA-256 mismatch: got {actual}, expected {expected}"
            )
    target.write_bytes(bundle_bytes)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true",
                        help="Validate vendor-lock.json and verify any materialized files")
    args = parser.parse_args()
    lock = json.loads(LOCK_FILE.read_text(encoding="utf-8"))
    errors = validate_lock(lock, check_outputs=args.check)
    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        return 1
    if args.check:
        print("vendor-lock.json OK")
        return 0
    cache = cache_dir()
    deps = lock["dependencies"]
    materialize_pele(deps["pele"], cache)
    materialize_quickjs(deps["quickjs"], cache)
    materialize_mathjax(deps["mathjax"], cache)
    print("Vendor sources ready under native/vendor/")
    return 0


if __name__ == "__main__":
    sys.exit(main())
