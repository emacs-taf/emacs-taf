"""Contract tests for scripts/native-release.py manifest and staging verification."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("native_release", ROOT / "scripts/native-release.py")
NATIVE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(NATIVE)


class NativeReleaseTests(unittest.TestCase):
    def sample_manifest(self, package="etaf-doc"):
        return {
            "schema": 1,
            "package": package,
            "modules": [
                {
                    "name": "etaf-doc-typeset-native",
                    "version": "1",
                    "description": "QuickJS Mermaid and MathJax renderer",
                    "platforms": {
                        "darwin-arm64": {
                            "file": "etaf-doc-typeset-native-v1-darwin-arm64.dylib",
                            "urls": [
                                "https://etaf.top/native/etaf-doc/1/etaf-doc-typeset-native-v1-darwin-arm64.dylib",
                            ],
                            "sha256": "a" * 64,
                            "size": 1024,
                        }
                    },
                }
            ],
        }

    def test_workspace_package_native_manifests_pass_verification(self):
        self.assertEqual([], NATIVE.verify_all(ROOT))
        import sys
        sys.path.insert(0, str(ROOT / "scripts"))
        import workspace_layout
        for pkg in ("etaf-doc", "etaf-media", "ekp"):
            self.assertTrue((workspace_layout.package_path(ROOT, pkg) / "native" / "manifest.json").is_file(), pkg)

    def test_validate_manifest_rejects_non_https_bad_sha_and_unsafe_filenames(self):
        self.assertEqual([], NATIVE.validate_manifest(self.sample_manifest(), expected_package="etaf-doc"))

        bad_url = self.sample_manifest()
        bad_url["modules"][0]["platforms"]["darwin-arm64"]["urls"] = ["http://example.com/a.dylib"]
        self.assertTrue(any("https://" in e for e in NATIVE.validate_manifest(bad_url)))

        bad_sha = self.sample_manifest()
        bad_sha["modules"][0]["platforms"]["darwin-arm64"]["sha256"] = "not-a-sha"
        self.assertTrue(any("sha256" in e for e in NATIVE.validate_manifest(bad_sha)))

        bad_file = self.sample_manifest()
        bad_file["modules"][0]["platforms"]["darwin-arm64"]["file"] = "../escape.dylib"
        self.assertTrue(any("filename" in e for e in NATIVE.validate_manifest(bad_file)))

        bad_ext = self.sample_manifest()
        bad_ext["modules"][0]["platforms"]["darwin-arm64"]["file"] = "mod.so"
        self.assertTrue(any("filename" in e for e in NATIVE.validate_manifest(bad_ext)))

        bad_pkg = self.sample_manifest(package="other")
        self.assertTrue(any("does not match" in e for e in NATIVE.validate_manifest(bad_pkg, expected_package="etaf-doc")))

    def test_assemble_and_stage_verifies_bytes_and_rejects_tampering(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            inp = base / "input"
            payload = b"native-binary-payload-bytes"
            sha = hashlib.sha256(payload).hexdigest()
            ver = NATIVE.NATIVE_PACKAGES["etaf-doc"]["version"]
            fname = f"etaf-doc-typeset-native-v{ver}-darwin-arm64.dylib"
            rel = f"etaf-doc/{ver}/{fname}"
            binary = inp / rel
            binary.parent.mkdir(parents=True)
            binary.write_bytes(payload)
            records = inp / "records"
            records.mkdir()
            (records / "etaf-doc-darwin-arm64.json").write_text(json.dumps({
                "package": "etaf-doc",
                "module": "etaf-doc-typeset-native",
                "version": ver,
                "platform": "darwin-arm64",
                "file": fname,
                "path": rel,
                "sha256": sha,
                "size": len(payload),
            }))
            stage = base / "staged"
            result = NATIVE.assemble_manifests(inp, write_packages=False, stage=stage, replace=True)
            self.assertEqual([], NATIVE.validate_index_manifest(result["index"], stage))
            self.assertEqual((stage / rel).read_bytes(), payload)

            # Tampering a staged binary must fail index verification.
            (stage / rel).write_bytes(b"corrupted")
            errs = NATIVE.validate_index_manifest(result["index"], stage)
            self.assertTrue(any("mismatch" in e for e in errs))

    def test_companion_libraries_validate_and_assemble_into_manifest_and_stage(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            mod_src = base / "etaf-video-mpv.dll"
            lib_src = base / "libmpv-2.dll"
            mod_payload = b"windows-mpv-module-v2-bytes"
            lib_payload = b"windows-companion-libmpv-bytes"
            mod_src.write_bytes(mod_payload)
            lib_src.write_bytes(lib_payload)

            inp = base / "builds"
            NATIVE.register_module("etaf-media", "windows-x86_64", mod_src, inp)
            NATIVE.register_library("etaf-media", "windows-x86_64", "libmpv-2.dll", "libmpv-2", lib_src, inp)

            stage = base / "stage"
            result = NATIVE.assemble_manifests(inp, write_packages=False, stage=stage, replace=True)
            manifest = result["manifests"]["etaf-media"]
            self.assertEqual([], NATIVE.validate_manifest(manifest, expected_package="etaf-media"))
            win_entry = manifest["modules"][0]["platforms"]["windows-x86_64"]
            self.assertIn("libraries", win_entry)
            self.assertEqual(1, len(win_entry["libraries"]))
            ver = NATIVE.NATIVE_PACKAGES["etaf-media"]["version"]
            lib_entry = win_entry["libraries"][0]
            self.assertEqual("libmpv-2.dll", lib_entry["name"])
            self.assertEqual(f"libmpv-2-v{ver}-windows-x86_64.dll", lib_entry["file"])
            self.assertEqual(len(lib_payload), lib_entry["size"])
            self.assertEqual([], NATIVE.validate_index_manifest(result["index"], stage))
            self.assertEqual(2, len(result["index"]["artifacts"]))
            self.assertEqual(lib_payload, (stage / f"etaf-media/{ver}/libmpv-2-v{ver}-windows-x86_64.dll").read_bytes())

            # Invalid companion library filename must be rejected.
            bad = json.loads(json.dumps(manifest))
            bad["modules"][0]["platforms"]["windows-x86_64"]["libraries"][0]["name"] = "../evil.dll"
            self.assertTrue(any("library name" in e for e in NATIVE.validate_manifest(bad)))

            # Assembled hosted index carries enriched catalog + artifact metadata.
            idx = result["index"]
            self.assertIn("modules", idx)
            self.assertEqual(ver, idx["modules"]["etaf-video-mpv"]["current_version"])
            self.assertEqual("current", idx["modules"]["etaf-video-mpv"]["versions"][ver]["status"])
            by_path = {a["path"]: a for a in idx["artifacts"]}
            lib_rec = by_path[f"etaf-media/{ver}/libmpv-2-v{ver}-windows-x86_64.dll"]
            self.assertEqual("library", lib_rec["role"])
            self.assertEqual("etaf-video-mpv", lib_rec["owner_module"])
            self.assertEqual("libmpv-2.dll", lib_rec["runtime_name"])
            self.assertIn("built_at", lib_rec)

    def test_enrich_index_manifest_backfills_catalog_and_rejects_bad_schema_fields(self):
        legacy = {
            "schema": 1,
            "artifacts": [
                {
                    "package": "etaf",
                    "module": "etaf-video-mpv",
                    "version": "1",
                    "platform": "darwin-arm64",
                    "path": "etaf/1/etaf-video-mpv-v1-darwin-arm64.dylib",
                    "sha256": "1" * 64,
                    "size": 34808,
                },
                {
                    "package": "etaf",
                    "module": "etaf-video-mpv",
                    "version": "2",
                    "platform": "windows-x86_64",
                    "path": "etaf/2/etaf-video-mpv-v2-windows-x86_64.dll",
                    "sha256": "2" * 64,
                    "size": 148712,
                },
                {
                    "package": "etaf",
                    "module": "libmpv-2",
                    "version": "2",
                    "platform": "windows-x86_64",
                    "path": "etaf/2/libmpv-2-v2-windows-x86_64.dll",
                    "sha256": "3" * 64,
                    "size": 121789952,
                },
                {
                    "package": "etaf-media",
                    "module": "etaf-video-mpv",
                    "version": "3",
                    "platform": "darwin-arm64",
                    "path": "etaf-media/3/etaf-video-mpv-v3-darwin-arm64.dylib",
                    "sha256": "4" * 64,
                    "size": 73048,
                },
                {
                    "package": "etaf-media",
                    "module": "etaf-video-mpv",
                    "version": "4",
                    "platform": "darwin-arm64",
                    "path": "etaf-media/4/etaf-video-mpv-v4-darwin-arm64.dylib",
                    "sha256": "5" * 64,
                    "size": 91976,
                },
            ],
        }
        enriched = NATIVE.enrich_index_manifest(legacy)
        self.assertEqual([], NATIVE.validate_index_manifest(enriched, allow_missing=True))
        mod = enriched["modules"]["etaf-video-mpv"]
        self.assertEqual("4", mod["current_version"])
        self.assertEqual("current", mod["versions"]["4"]["status"])
        self.assertEqual("0.1.8", mod["versions"]["4"]["min_package_version"])
        self.assertEqual("archived", mod["versions"]["3"]["status"])
        self.assertEqual("0.1.7", mod["versions"]["3"]["max_package_version"])
        self.assertEqual("archived", mod["versions"]["2"]["status"])
        self.assertEqual("0.1.3", mod["versions"]["2"]["max_package_version"])
        self.assertEqual("archived", mod["versions"]["1"]["status"])
        self.assertEqual("0.3.13", mod["versions"]["1"]["max_package_version"])
        by_path = {a["path"]: a for a in enriched["artifacts"]}
        self.assertEqual("library", by_path["etaf/2/libmpv-2-v2-windows-x86_64.dll"]["role"])
        self.assertEqual("etaf-video-mpv", by_path["etaf/2/libmpv-2-v2-windows-x86_64.dll"]["owner_module"])
        self.assertEqual("3" * 64, by_path["etaf/2/libmpv-2-v2-windows-x86_64.dll"]["sha256"])

        # Reject invalid optional fields and unknown keys.
        bad_role = json.loads(json.dumps(enriched))
        bad_role["artifacts"][0]["role"] = "driver"
        self.assertTrue(any("role" in e for e in NATIVE.validate_index_manifest(bad_role)))

        bad_key = json.loads(json.dumps(enriched))
        bad_key["artifacts"][0]["secret"] = "nope"
        self.assertTrue(any("unexpected fields" in e for e in NATIVE.validate_index_manifest(bad_key)))

        bad_mod = json.loads(json.dumps(enriched))
        bad_mod["modules"]["etaf-video-mpv"]["versions"]["2"]["status"] = "beta"
        self.assertTrue(any("status" in e for e in NATIVE.validate_index_manifest(bad_mod)))

    def test_resolve_emacs_include_honors_env_probe_and_binary_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            inc = base / "emacs" / "include"
            bin_dir = base / "emacs" / "bin"
            inc.mkdir(parents=True)
            bin_dir.mkdir(parents=True)
            (inc / "emacs-module.h").write_text("/* header */\n", encoding="utf-8")
            fake_emacs = bin_dir / "emacs"
            fake_emacs.write_text("#!/bin/sh\n", encoding="utf-8")

            with mock.patch.dict(os.environ, {"EMACS_INCLUDE": str(inc)}, clear=False):
                self.assertEqual(inc.resolve().as_posix(), NATIVE.resolve_emacs_include("emacs"))

            env_root = {k: v for k, v in os.environ.items() if k not in ("EMACS_INCLUDE", "EMACS_MODULE_INCLUDE")}
            env_root["EMACS_ROOT"] = str(base / "emacs")
            with mock.patch.dict(os.environ, env_root, clear=True):
                self.assertEqual(inc.resolve().as_posix(), NATIVE.resolve_emacs_include("emacs"))

            clean_env = {
                k: v for k, v in os.environ.items()
                if k not in ("EMACS_INCLUDE", "EMACS_MODULE_INCLUDE", "EMACS_ROOT")
            }
            fake_proc = subprocess.CompletedProcess(["emacs"], 0, stdout=str(inc) + "\n", stderr="")
            with mock.patch.dict(os.environ, clean_env, clear=True), \
                 mock.patch.object(NATIVE.subprocess, "run", return_value=fake_proc):
                self.assertEqual(inc.resolve().as_posix(), NATIVE.resolve_emacs_include("emacs"))

            # When Emacs probe fails, fall back to resolving `<bin>/../include`.
            failed_proc = subprocess.CompletedProcess(["emacs"], 1, stdout="", stderr="err")
            with mock.patch.dict(os.environ, clean_env, clear=True), \
                 mock.patch.object(NATIVE.subprocess, "run", return_value=failed_proc), \
                 mock.patch.object(NATIVE.shutil, "which", return_value=str(fake_emacs)):
                self.assertEqual(inc.resolve().as_posix(), NATIVE.resolve_emacs_include("emacs"))

            # When nothing exists, fail fast with an actionable error.
            with mock.patch.dict(os.environ, clean_env, clear=True), \
                 mock.patch.object(NATIVE.subprocess, "run", return_value=failed_proc), \
                 mock.patch.object(NATIVE.shutil, "which", return_value=None):
                with self.assertRaisesRegex(ValueError, "emacs-module\\.h"):
                    NATIVE.resolve_emacs_include("missing-emacs")

    def test_build_package_passes_emacs_include_for_windows_targets(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            inc = base / "emacs" / "include"
            inc.mkdir(parents=True)
            (inc / "emacs-module.h").write_text("/* header */\n", encoding="utf-8")
            out = base / "out"
            calls = []

            def fake_run(cmd, env=None, capture_output=True, text=True, timeout=300):
                calls.append((list(cmd), dict(env or {})))
                if cmd[0] == "make":
                    work = Path(cmd[2])
                    if (work / "etaf_doc_typeset.c").is_file():
                        (work / "etaf-doc-typeset-native.dll").write_bytes(b"dll-bytes")
                    else:
                        (work / "ekp.dll").write_bytes(b"dll-bytes")
                else:
                    work = Path(cmd[1]).parent
                    (work / "etaf-video-mpv.dll").write_bytes(b"dll-bytes")
                return subprocess.CompletedProcess(cmd, 0, stdout="ok\n", stderr="")

            with mock.patch.object(NATIVE, "resolve_emacs_include", return_value=inc.as_posix()), \
                 mock.patch.object(NATIVE, "host_platform", return_value="windows-x86_64"), \
                 mock.patch.object(NATIVE.sys, "platform", "win32"), \
                 mock.patch.object(NATIVE.subprocess, "run", side_effect=fake_run):
                for pkg in ("etaf-doc", "etaf-media", "ekp"):
                    NATIVE.build_package(pkg, out, "emacs", skip_smoke=True)

            self.assertEqual(3, len(calls))
            for cmd, env in calls:
                self.assertEqual(inc.as_posix(), env.get("EMACS_INCLUDE"))
                self.assertEqual(inc.as_posix(), env.get("EMACS_MODULE_INCLUDE"))
                self.assertEqual(inc.parent.as_posix(), env.get("EMACS_ROOT"))
                if cmd[0] == "make":
                    self.assertIn(f"EMACS_INCLUDE={inc.as_posix()}", cmd)

    def test_native_makefiles_do_not_emit_empty_emacs_root_or_nil_include(self):
        for rel in ("core/packages/ekp/native/Makefile",):
            text = (ROOT / rel).read_text(encoding="utf-8")
            self.assertNotIn('(file-name-directory (or (locate-file', text, rel)
            native_dir = (ROOT / rel).parent
            unset = subprocess.run(
                ["make", "-n", "-C", str(native_dir), "OS=Windows_NT", "EMACS_ROOT=", "EMACS=false"],
                capture_output=True, text=True, check=True,
            )
            self.assertNotIn("-I/include", unset.stdout, rel)
            self.assertNotIn("-Inil", unset.stdout, rel)
            explicit = subprocess.run(
                ["make", "-n", "-C", str(native_dir), "OS=Windows_NT",
                 "EMACS_INCLUDE=C:/emacs/include", "EMACS=false"],
                capture_output=True, text=True, check=True,
            )
            self.assertIn("-IC:/emacs/include", explicit.stdout, rel)
            self.assertNotIn("EMACS_INCLUDE / EMACS_ROOT is not set", explicit.stderr, rel)

    def test_etaf_doc_fetch_vendor_lock_and_windows_npx_resolution(self):
        fv_path = ROOT / "core/packages/etaf-doc/native/fetch-vendor.py"
        spec = importlib.util.spec_from_file_location("etaf_doc_fetch_vendor", fv_path)
        fv = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fv)

        lock = json.loads((fv_path.parent / "vendor-lock.json").read_text(encoding="utf-8"))
        self.assertEqual([], fv.validate_lock(lock, check_outputs=False))
        mj = lock["dependencies"]["mathjax"]
        self.assertIn("archive_sha256", mj)
        self.assertIn("mhchemparser", mj.get("bundled_dependencies", {}))
        self.assertIn("archive_sha256", mj["bundled_dependencies"]["mhchemparser"])

        # Windows `.CMD` npx path must be preserved verbatim (never bare "npx")
        # and mismatched local esbuild versions must fall back to pinned npx.
        mismatched = subprocess.CompletedProcess(["esbuild"], 0, stdout="0.27.2\n", stderr="")
        with mock.patch.object(fv.shutil, "which", side_effect=lambda name: (
            r"C:\tools\esbuild.exe" if name == "esbuild" else r"C:\nodejs\npx.CMD"
        )), mock.patch.object(fv.subprocess, "run", return_value=mismatched):
            self.assertEqual([r"C:\nodejs\npx.CMD", "--yes", "esbuild@0.25.0"],
                             fv._resolve_esbuild_cmd("0.25.0"))


if __name__ == "__main__":
    unittest.main()
