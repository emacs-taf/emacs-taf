"""Exercise the deployment CLI against a real local HTTP server and filesystem."""
import functools
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[2]
# The archive primitives belong to the container that owns them.
CONTAINER = next((p for p in ROOT.parents if (p / "workspace.json").is_file()), ROOT.parents[1])


@unittest.skipIf(os.name == "nt", "Deployment runs on the POSIX web host")
class DeploymentTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.base = self.work / "site"
        (self.base / "releases").mkdir(parents=True)
        self.tools = self.work / "tools"
        self.tools.mkdir()
        shutil.copyfile(ROOT / "site/scripts/deploy-release.py", self.tools / "deploy-release.py")
        shutil.copyfile(CONTAINER / "scripts/package_archive.py", self.tools / "package_archive.py")
        self.broken = False
        owner = self

        class Handler(SimpleHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def do_GET(self):
                current = owner.base / "current/index.html"
                if owner.broken and current.exists() and current.read_text() == "bad deployment":
                    self.send_error(503, "Fixture web-serving failure")
                else:
                    super().do_GET()

        self.http = ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(
            Handler, directory=str(self.base / "current")))
        self.thread = threading.Thread(target=self.http.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.close_http)
        self.url = f"http://127.0.0.1:{self.http.server_port}"
        self.sequence = 0

    def close_http(self):
        self.http.shutdown()
        self.http.server_close()
        self.thread.join(timeout=5)

    def package(self, version="1.0.0", body=""):
        self.sequence += 1
        source = self.work / f"source-{self.sequence}"
        source.mkdir()
        (source / "example.el").write_text(
            ';;; -*- lexical-binding: t; -*-\n;;; example.el --- Fixture\n'
            f';; Version: {version}\n;; Package-Requires: ((emacs "29.1"))\n'
            f"{body}\n(provide 'example)\n")
        output = self.work / f"archive-{self.sequence}"
        result = subprocess.run([sys.executable, str(CONTAINER / "scripts/package_archive.py"),
                                 "build", "--directory", str(output), "--package", f"example={source}"],
                                capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        return output

    def payload(self, *, page=None, packages=None):
        self.sequence += 1
        output = self.work / f"payload-{self.sequence}.tgz"
        with tarfile.open(output, "w:gz") as archive:
            if page is not None:
                value = page.encode()
                for name in ("index.html", "zh-cn/index.html", "introduction/index.html",
                             "zh-cn/introduction/index.html", "symbol-index/index.html", "zh-cn/symbol-index/index.html"):
                    member = tarfile.TarInfo(name)
                    member.size = len(value)
                    archive.addfile(member, io.BytesIO(value))
            if packages:
                for path in packages.iterdir():
                    archive.add(path, arcname="packages/" + path.name)
        return output

    def deploy(self, payload, mode, *, success=True, release=None):
        self.sequence += 1
        stamp = release or f"20261017T120000Z-{self.sequence:08x}"
        result = subprocess.run(
            [sys.executable, str(self.tools / "deploy-release.py"), "--base", str(self.base),
             "--archive", str(payload), "--release", stamp, "--mode", mode, "--keep", "2",
             "--verify-url", self.url], capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        if success:
            self.assertEqual(json.loads(result.stdout)["release"], stamp)
            self.assertEqual((self.base / "current").resolve().name, stamp)
        return result

    def test_package_and_site_publications_preserve_all_old_downloads_after_pruning(self):
        first = self.package()
        old = (first / "example-1.0.0.tar").read_bytes()
        self.deploy(self.payload(page="site one", packages=first), "combined")
        self.deploy(self.payload(packages=self.package("1.1.0")), "packages")
        self.assertEqual((self.base / "current/index.html").read_text(), "site one")
        self.deploy(self.payload(page="site two"), "site")
        self.deploy(self.payload(packages=self.package("1.2.0")), "packages")
        self.assertEqual((self.base / "current/index.html").read_text(), "site two")
        public = self.base / "current/packages"
        self.assertEqual((public / "example-1.0.0.tar").read_bytes(), old)
        self.assertTrue((public / "example-1.1.0.tar").is_file())
        self.assertEqual(len(list((self.base / "releases").iterdir())), 2)
        self.assertEqual({path.name for path in public.iterdir()}, {
            "archive-contents", "manifest.json", "example-1.0.0.tar", "example-1.1.0.tar", "example-1.2.0.tar"})

    def test_same_version_changed_bytes_and_downgrades_preserve_current(self):
        self.deploy(self.payload(page="stable", packages=self.package()), "combined")
        previous = (self.base / "current").readlink()
        changed = self.package(body=";; Different source bytes")
        result = self.deploy(self.payload(packages=changed), "packages", success=False)
        self.assertIn("Immutable package differs", result.stderr)
        result = self.deploy(self.payload(packages=self.package("0.9.0")), "packages", success=False)
        self.assertIn("downgrade", result.stderr)
        self.assertEqual((self.base / "current").readlink(), previous)

    def test_http_failure_restores_and_verifies_the_previous_release(self):
        self.deploy(self.payload(page="stable", packages=self.package()), "combined")
        previous = (self.base / "current").readlink()
        self.broken = True
        result = self.deploy(self.payload(page="bad deployment"), "site", success=False)
        self.assertIn("Rollback verified", result.stderr)
        self.assertEqual((self.base / "current").readlink(), previous)
        self.assertEqual(len(list((self.base / "releases").iterdir())), 1)

    def test_failed_first_publication_leaves_no_current(self):
        self.broken = True
        self.deploy(self.payload(page="bad deployment"), "site", success=False)
        self.assertFalse((self.base / "current").exists())
        self.assertFalse(list((self.base / "releases").iterdir()))

    def test_links_traversal_duplicates_and_special_members_are_rejected(self):
        self.deploy(self.payload(page="stable"), "site")
        previous = (self.base / "current").readlink()
        for name, kind in (("../escape", tarfile.REGTYPE), ("/tmp/escape", tarfile.REGTYPE),
                           ("link", tarfile.SYMTYPE), ("hardlink", tarfile.LNKTYPE),
                           ("device", tarfile.CHRTYPE), ("duplicate", tarfile.REGTYPE)):
            with self.subTest(name=name):
                payload = self.work / "unsafe.tar"
                with tarfile.open(payload, "w") as archive:
                    member = tarfile.TarInfo(name)
                    member.type = kind
                    member.linkname = "../../escape"
                    archive.addfile(member, io.BytesIO(b""))
                    if name == "duplicate":
                        archive.addfile(member, io.BytesIO(b""))
                self.deploy(payload, "site", success=False)
                self.assertEqual((self.base / "current").readlink(), previous)
        self.assertFalse((self.base / "escape").exists())
        self.assertFalse(list(self.base.glob(".deploy-*")))

    def test_private_files_index_corruption_and_unversioned_archives_never_publish(self):
        self.deploy(self.payload(page="stable"), "site")
        previous = (self.base / "current").readlink()
        for name in ("installation.json", "installation.log", "unlisted-1.0.tar", "archive-contents"):
            with self.subTest(name=name):
                archive = self.package()
                (archive / name).write_text("must not publish")
                self.deploy(self.payload(packages=archive), "packages", success=False)
                self.assertEqual((self.base / "current").readlink(), previous)

    def test_lock_rejects_a_concurrent_deployment_without_changing_current(self):
        import fcntl
        self.deploy(self.payload(page="stable"), "site")
        previous = (self.base / "current").readlink()
        with (self.base / ".deploy.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.deploy(self.payload(page="concurrent"), "site", success=False)
        self.assertIn("site lock", result.stderr)
        self.assertEqual((self.base / "current").readlink(), previous)

    def test_missing_reference_pages_and_reused_release_identity_are_rejected(self):
        self.deploy(self.payload(page="stable"), "site")
        previous = (self.base / "current").readlink()
        self.deploy(self.payload(page="changed"), "site", release=previous.name, success=False)
        payload = self.work / "incomplete.tar"
        with tarfile.open(payload, "w") as archive:
            member = tarfile.TarInfo("index.html")
            archive.addfile(member, io.BytesIO(b""))
        result = self.deploy(payload, "site", success=False)
        self.assertIn("reference page", result.stderr)
        self.assertEqual((self.base / "current").readlink(), previous)

    def test_package_index_page_is_published_and_survives_a_site_only_release(self):
        archive = self.package()
        (archive / "index.html").write_text("<html>archive index</html>")
        self.deploy(self.payload(page="site one", packages=archive), "combined")
        current = self.base / "current/packages/index.html"
        self.assertEqual(current.read_text(), "<html>archive index</html>")
        self.deploy(self.payload(page="site two"), "site")
        self.assertEqual(current.read_text(), "<html>archive index</html>")
        self.assertEqual((self.base / "current/index.html").read_text(), "site two")

    def test_package_detail_pages_are_published_and_survive_a_site_only_release(self):
        archive = self.package()
        (archive / "index.html").write_text("<html>archive index</html>")
        (archive / "example").mkdir()
        (archive / "example/index.html").write_text("<html>example package</html>")
        self.deploy(self.payload(page="site one", packages=archive), "combined")
        current = self.base / "current/packages/example/index.html"
        self.assertEqual(current.read_text(), "<html>example package</html>")
        self.deploy(self.payload(page="site two"), "site")
        self.assertEqual(current.read_text(), "<html>example package</html>")

    def test_unindexed_detail_directory_or_extra_page_is_rejected(self):
        self.deploy(self.payload(page="stable"), "site")
        previous = (self.base / "current").readlink()
        for name in ("not-a-package", "example"):
            with self.subTest(directory=name):
                archive = self.package()
                (archive / name).mkdir()
                (archive / name / "index.html").write_text("<html>x</html>")
                if name == "example":
                    (archive / name / "extra.txt").write_text("not public")
                self.deploy(self.payload(packages=archive), "packages", success=False)
                self.assertEqual((self.base / "current").readlink(), previous)

    def test_manifest_update_dates_are_published_and_must_cover_every_package(self):
        self.deploy(self.payload(page="stable"), "site")
        archive = self.package()
        path = archive / "manifest.json"
        document = json.loads(path.read_text())
        document["updated"] = {"example": "2026-10-20T22:40:00+08:00"}
        path.write_text(json.dumps(document))
        self.deploy(self.payload(packages=archive), "packages")
        served = json.loads((self.base / "current/packages/manifest.json").read_text())
        self.assertEqual(served["updated"], {"example": "2026-10-20T22:40:00+08:00"})
        previous = (self.base / "current").readlink()
        for broken in ({"example": "2026-10-20"},
                       {"other": "2026-10-20T22:40:00+08:00"},
                       {"example": 20261020},
                       ["2026-10-20T22:40:00+08:00"]):
            with self.subTest(updated=broken):
                document["updated"] = broken
                path.write_text(json.dumps(document))
                result = self.deploy(self.payload(packages=archive), "packages", success=False)
                self.assertIn("update dates", result.stderr)
                self.assertEqual((self.base / "current").readlink(), previous)

    def test_site_only_cannot_replace_packages_and_package_only_needs_a_site(self):
        package = self.package()
        self.deploy(self.payload(packages=package), "packages", success=False)
        self.deploy(self.payload(page="stable"), "site")
        result = self.deploy(self.payload(page="changed", packages=package), "site", success=False)
        self.assertIn("Site-only", result.stderr)
        self.assertEqual((self.base / "current/index.html").read_text(), "stable")

    def native_payload(self, artifacts, index_html=None, *, modules=None, metadata_only=False):
        """Build a native-only payload from {relpath: (pkg, mod, ver, plat, bytes[, extra_dict])}."""
        import hashlib
        self.sequence += 1
        output = self.work / f"native-payload-{self.sequence}.tgz"
        records = []
        with tarfile.open(output, "w:gz") as archive:
            for rel, entry in sorted(artifacts.items()):
                pkg, mod, ver, plat, data = entry[:5]
                extra = entry[5] if len(entry) > 5 else {}
                rec = {
                    "package": pkg, "module": mod, "version": ver,
                    "platform": plat, "path": rel,
                    "sha256": hashlib.sha256(data).hexdigest(), "size": len(data),
                    **extra,
                }
                records.append(rec)
                if not metadata_only:
                    member = tarfile.TarInfo("native/" + rel)
                    member.size = len(data)
                    archive.addfile(member, io.BytesIO(data))
            manifest_doc = {"schema": 1, "artifacts": records}
            if modules is not None:
                manifest_doc["modules"] = modules
            manifest_bytes = (json.dumps(manifest_doc, indent=2) + "\n").encode()
            member = tarfile.TarInfo("native/manifest.json")
            member.size = len(manifest_bytes)
            archive.addfile(member, io.BytesIO(manifest_bytes))
            if index_html is not None:
                index_bytes = index_html.encode()
                member = tarfile.TarInfo("native/index.html")
                member.size = len(index_bytes)
                archive.addfile(member, io.BytesIO(index_bytes))
        return output

    def test_native_artifacts_publish_merge_preserve_and_enforce_immutability(self):
        self.deploy(self.payload(page="site one", packages=self.package()), "combined")
        arm_rel = "etaf-doc/1/etaf-doc-typeset-native-v1-darwin-arm64.dylib"
        x64_rel = "etaf-doc/1/etaf-doc-typeset-native-v1-linux-x86_64.so"
        self.deploy(self.native_payload({
            arm_rel: ("etaf-doc", "etaf-doc-typeset-native", "1", "darwin-arm64", b"arm64-bytes"),
        }, index_html="<h1>Native v1</h1>"), "native")
        self.assertEqual((self.base / "current/native" / arm_rel).read_bytes(), b"arm64-bytes")
        self.assertEqual((self.base / "current/native/index.html").read_text(), "<h1>Native v1</h1>")

        # Incremental platform upload merges rather than wiping earlier platforms.
        self.deploy(self.native_payload({
            x64_rel: ("etaf-doc", "etaf-doc-typeset-native", "1", "linux-x86_64", b"linux-bytes"),
        }), "native")
        self.assertEqual((self.base / "current/native" / arm_rel).read_bytes(), b"arm64-bytes")
        self.assertEqual((self.base / "current/native" / x64_rel).read_bytes(), b"linux-bytes")
        self.assertEqual((self.base / "current/native/index.html").read_text(), "<h1>Native v1</h1>")
        manifest = json.loads((self.base / "current/native/manifest.json").read_text())
        self.assertEqual([item["path"] for item in manifest["artifacts"]], [arm_rel, x64_rel])

        # Subsequent site and package deploys preserve native/ intact.
        self.deploy(self.payload(page="site two"), "site")
        self.deploy(self.payload(packages=self.package("1.1.0")), "packages")
        self.assertEqual((self.base / "current/native" / arm_rel).read_bytes(), b"arm64-bytes")
        self.assertEqual((self.base / "current/native" / x64_rel).read_bytes(), b"linux-bytes")
        self.assertEqual((self.base / "current/native/index.html").read_text(), "<h1>Native v1</h1>")

        # Re-uploading a different byte payload under an existing versioned path is refused.
        previous = (self.base / "current").readlink()
        result = self.deploy(self.native_payload({
            arm_rel: ("etaf-doc", "etaf-doc-typeset-native", "1", "darwin-arm64", b"tampered"),
        }), "native", success=False)
        self.assertIn("Immutable native artifact differs", result.stderr)
        self.assertEqual((self.base / "current").readlink(), previous)

    def media_payload(self, assets, index_html=None):
        """Build a media-only payload from {relpath: (namespace, bytes)}."""
        import hashlib
        self.sequence += 1
        output = self.work / f"media-payload-{self.sequence}.tgz"
        records = []
        with tarfile.open(output, "w:gz") as archive:
            for rel, (namespace, data) in sorted(assets.items()):
                records.append({
                    "namespace": namespace,
                    "path": rel,
                    "sha256": hashlib.sha256(data).hexdigest(),
                    "size": len(data),
                })
                member = tarfile.TarInfo("media/" + rel)
                member.size = len(data)
                archive.addfile(member, io.BytesIO(data))
            manifest_bytes = (json.dumps({"schema": 1, "assets": records}, indent=2) + "\n").encode()
            member = tarfile.TarInfo("media/manifest.json")
            member.size = len(manifest_bytes)
            archive.addfile(member, io.BytesIO(manifest_bytes))
            if index_html is not None:
                index_bytes = index_html.encode()
                member = tarfile.TarInfo("media/index.html")
                member.size = len(index_bytes)
                archive.addfile(member, io.BytesIO(index_bytes))
        return output

    def test_media_assets_publish_merge_update_and_preserve(self):
        self.deploy(self.payload(page="site one", packages=self.package()), "combined")
        shot_a = "etaf-bili/etaf-bili-wide.webp"
        shot_b = "site/shots/etaf-ncm.webp"
        self.deploy(self.media_payload({
            shot_a: ("etaf-bili", b"webp-v1"),
        }, index_html="<h1>Media v1</h1>"), "media")
        self.assertEqual((self.base / "current/media" / shot_a).read_bytes(), b"webp-v1")
        self.assertEqual((self.base / "current/media/index.html").read_text(), "<h1>Media v1</h1>")

        # Incremental upload merges new asset, allows updating an existing screenshot,
        # and inherits index.html when omitted.
        self.deploy(self.media_payload({
            shot_a: ("etaf-bili", b"webp-v2"),
            shot_b: ("site", b"site-shot-bytes"),
        }), "media")
        self.assertEqual((self.base / "current/media" / shot_a).read_bytes(), b"webp-v2")
        self.assertEqual((self.base / "current/media" / shot_b).read_bytes(), b"site-shot-bytes")
        self.assertEqual((self.base / "current/media/index.html").read_text(), "<h1>Media v1</h1>")

        # Subsequent site and package deploys preserve media/ and index.html intact.
        self.deploy(self.payload(page="site two"), "site")
        self.deploy(self.payload(packages=self.package("1.1.0")), "packages")
        self.assertEqual((self.base / "current/media" / shot_a).read_bytes(), b"webp-v2")
        self.assertEqual((self.base / "current/media" / shot_b).read_bytes(), b"site-shot-bytes")
        self.assertEqual((self.base / "current/media/index.html").read_text(), "<h1>Media v1</h1>")
        manifest = json.loads((self.base / "current/media/manifest.json").read_text())
        self.assertEqual([a["path"] for a in manifest["assets"]], [shot_a, shot_b])

    def test_native_metadata_enrichment_and_version_archiving_preserve_binaries(self):
        self.deploy(self.payload(page="site one", packages=self.package()), "combined")
        v1_rel = "etaf/1/etaf-video-mpv-v1-darwin-arm64.dylib"
        v2_rel = "etaf/2/etaf-video-mpv-v2-windows-x86_64.dll"
        lib_rel = "etaf/2/libmpv-2-v2-windows-x86_64.dll"
        self.deploy(self.native_payload({
            v1_rel: ("etaf", "etaf-video-mpv", "1", "darwin-arm64", b"mpv-v1"),
            v2_rel: ("etaf", "etaf-video-mpv", "2", "windows-x86_64", b"mpv-v2"),
            lib_rel: ("etaf", "libmpv-2", "2", "windows-x86_64", b"libmpv-bytes"),
        }, index_html="<h1>Legacy</h1>"), "native")

        # Metadata-only + page-only deploy enriches manifest without re-sending binary bytes.
        modules_meta = {
            "etaf-video-mpv": {
                "package": "etaf",
                "current_version": "2",
                "description": "libmpv GPU module",
                "used_by": ["etaf-video-player"],
                "versions": {
                    "2": {"status": "current", "min_package_version": "0.3.14", "released": "2026-11-26T17:16:50Z"},
                    "1": {"status": "archived", "max_package_version": "0.3.13", "released": "2026-11-25T13:42:04Z"},
                },
            }
        }
        self.deploy(self.native_payload({
            v1_rel: ("etaf", "etaf-video-mpv", "1", "darwin-arm64", b"mpv-v1",
                     {"role": "module", "owner_module": "etaf-video-mpv", "built_at": "2026-11-25T13:42:04Z"}),
            v2_rel: ("etaf", "etaf-video-mpv", "2", "windows-x86_64", b"mpv-v2",
                     {"role": "module", "owner_module": "etaf-video-mpv", "built_at": "2026-11-26T17:16:50Z"}),
            lib_rel: ("etaf", "libmpv-2", "2", "windows-x86_64", b"libmpv-bytes",
                      {"role": "library", "owner_module": "etaf-video-mpv", "runtime_name": "libmpv-2.dll",
                       "note": "Windows runtime library", "built_at": "2026-11-26T17:16:50Z"}),
        }, index_html="<h1>Enriched</h1>", modules=modules_meta, metadata_only=True), "native")

        served = json.loads((self.base / "current/native/manifest.json").read_text())
        self.assertEqual((self.base / "current/native/index.html").read_text(), "<h1>Enriched</h1>")
        self.assertEqual((self.base / "current/native" / lib_rel).read_bytes(), b"libmpv-bytes")
        self.assertEqual(served["modules"]["etaf-video-mpv"]["versions"]["1"]["status"], "archived")
        by_path = {item["path"]: item for item in served["artifacts"]}
        self.assertEqual(by_path[lib_rel]["role"], "library")
        self.assertEqual(by_path[lib_rel]["owner_module"], "etaf-video-mpv")

        # Deploying v3 automatically flips v2 from current to archived while keeping v1 history.
        v3_rel = "etaf/3/etaf-video-mpv-v3-darwin-arm64.dylib"
        self.deploy(self.native_payload({
            v3_rel: ("etaf", "etaf-video-mpv", "3", "darwin-arm64", b"mpv-v3",
                     {"role": "module", "owner_module": "etaf-video-mpv", "built_at": "2026-12-01T00:00:00Z"}),
        }, modules={
            "etaf-video-mpv": {
                "package": "etaf",
                "current_version": "3",
                "description": "libmpv GPU module v3",
                "versions": {"3": {"status": "current", "min_package_version": "0.4.0"}},
            }
        }), "native")
        served_v3 = json.loads((self.base / "current/native/manifest.json").read_text())
        vers = served_v3["modules"]["etaf-video-mpv"]["versions"]
        self.assertEqual(vers["3"]["status"], "current")
        self.assertEqual(vers["2"]["status"], "archived")
        self.assertEqual(vers["1"]["status"], "archived")

        # Unknown metadata field is rejected and current release stays intact.
        previous = (self.base / "current").readlink()
        bad = self.deploy(self.native_payload({
            v3_rel: ("etaf", "etaf-video-mpv", "3", "darwin-arm64", b"mpv-v3", {"unknown": "bad"}),
        }, metadata_only=True), "native", success=False)
        self.assertIn("Invalid native artifact record", bad.stderr)
        self.assertEqual((self.base / "current").readlink(), previous)

    def test_og_cards_deploy_verify_and_preserve_across_packages_native_and_media(self):
        archive = self.package()
        (archive / "index.html").write_text("<h1>Packages</h1>")
        (archive / "og.png").write_bytes(b"\x89PNG\r\n\x1a\npackages-og")
        (archive / "example").mkdir()
        (archive / "example/index.html").write_text("<h1>example</h1>")
        self.deploy(self.payload(page="site", packages=archive), "combined")
        self.assertEqual((self.base / "current/packages/og.png").read_bytes(), b"\x89PNG\r\n\x1a\npackages-og")

        # Native and media payloads accept unindexed og.png alongside index.html and preserve it.
        native_tgz = self.work / "native-og.tgz"
        bin_bytes = b"native-bin"
        import hashlib
        native_manifest = {
            "schema": 1,
            "artifacts": [{
                "package": "ekp", "module": "ekp", "version": "1",
                "platform": "darwin-arm64", "path": "ekp/1/ekp-v1-darwin-arm64.dylib",
                "sha256": hashlib.sha256(bin_bytes).hexdigest(), "size": len(bin_bytes),
            }],
        }
        with tarfile.open(native_tgz, "w:gz") as tar:
            for name, raw in (
                ("native/ekp/1/ekp-v1-darwin-arm64.dylib", bin_bytes),
                ("native/manifest.json", (json.dumps(native_manifest) + "\n").encode()),
                ("native/index.html", b"<h1>Native</h1>"),
                ("native/og.png", b"\x89PNG\r\n\x1a\nnative-og"),
            ):
                m = tarfile.TarInfo(name)
                m.size = len(raw)
                tar.addfile(m, io.BytesIO(raw))
        self.deploy(native_tgz, "native")
        self.assertEqual((self.base / "current/native/og.png").read_bytes(), b"\x89PNG\r\n\x1a\nnative-og")

        media_tgz = self.work / "media-og.tgz"
        shot_bytes = b"webp-shot"
        media_manifest = {
            "schema": 1,
            "assets": [{
                "namespace": "site", "path": "site/shots/demo.webp",
                "sha256": hashlib.sha256(shot_bytes).hexdigest(), "size": len(shot_bytes),
            }],
        }
        with tarfile.open(media_tgz, "w:gz") as tar:
            for name, raw in (
                ("media/site/shots/demo.webp", shot_bytes),
                ("media/manifest.json", (json.dumps(media_manifest) + "\n").encode()),
                ("media/index.html", b"<h1>Media</h1>"),
                ("media/og.png", b"\x89PNG\r\n\x1a\nmedia-og"),
            ):
                m = tarfile.TarInfo(name)
                m.size = len(raw)
                tar.addfile(m, io.BytesIO(raw))
        self.deploy(media_tgz, "media")
        self.assertEqual((self.base / "current/media/og.png").read_bytes(), b"\x89PNG\r\n\x1a\nmedia-og")

        # Subsequent site-only deploy preserves all three og.png cards intact.
        self.deploy(self.payload(page="site v2"), "site")
        self.assertEqual((self.base / "current/packages/og.png").read_bytes(), b"\x89PNG\r\n\x1a\npackages-og")
        self.assertEqual((self.base / "current/native/og.png").read_bytes(), b"\x89PNG\r\n\x1a\nnative-og")
        self.assertEqual((self.base / "current/media/og.png").read_bytes(), b"\x89PNG\r\n\x1a\nmedia-og")

    def test_publish_cloudflare_purge_hook(self):
        import importlib.util
        from unittest import mock

        spec = importlib.util.spec_from_file_location("etaf_publish", ROOT / "site/scripts/publish.py")
        pub = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pub)

        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("CLOUDFLARE_API_TOKEN", None)
            os.environ.pop("CLOUDFLARE_ZONE_ID", None)
            self.assertFalse(pub.purge_cloudflare_cache("site"))

        calls = []

        class FakeResp:
            def __init__(self, body):
                self._body = body

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

            def read(self):
                return self._body

        def fake_urlopen(req, timeout=30):
            calls.append((req.full_url, req.get_method(), req.get_header("Authorization"), json.loads(req.data)))
            return FakeResp(b'{"success": true, "errors": []}')

        with mock.patch.dict(os.environ, {"CLOUDFLARE_API_TOKEN": "tok-123", "CLOUDFLARE_ZONE_ID": "zone-abc"}):
            with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
                self.assertTrue(pub.purge_cloudflare_cache("site"))
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][0], "https://api.cloudflare.com/client/v4/zones/zone-abc/purge_cache")
        self.assertEqual(calls[0][1], "POST")
        self.assertEqual(calls[0][2], "Bearer tok-123")
        self.assertEqual(calls[0][3], {"purge_everything": True})

        with mock.patch.dict(os.environ, {"CLOUDFLARE_API_TOKEN": "tok-123", "CLOUDFLARE_ZONE_ID": "zone-abc"}):
            with mock.patch("urllib.request.urlopen", side_effect=OSError("network down")):
                self.assertFalse(pub.purge_cloudflare_cache("site"))

    def test_publish_aliyun_esa_purge_hook(self):
        import importlib.util
        from unittest import mock

        spec = importlib.util.spec_from_file_location("etaf_publish_esa", ROOT / "site/scripts/publish.py")
        pub = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pub)

        missing_cfg = str(self.base / "nonexistent-esa.json")
        with mock.patch.dict(os.environ, {"ALIYUN_ESA_CONFIG_FILE": missing_cfg}, clear=False):
            os.environ.pop("ALIYUN_ESA_ACCESS_KEY_ID", None)
            os.environ.pop("ALIYUN_ESA_ACCESS_KEY_SECRET", None)
            os.environ.pop("ALIYUN_ESA_SITE_ID", None)
            self.assertFalse(pub.purge_aliyun_esa_cache("site"))

        calls = []

        class FakeOpener:
            def open(self, req, timeout=30):
                action = req.get_header("X-acs-action")
                auth = req.get_header("Authorization")
                calls.append((req.full_url, req.get_method(), action, auth))
                if action == "ListSites":
                    body = b'{"Sites":[{"SiteId":987654,"SiteName":"etaf.top"}]}'
                else:
                    body = b'{"RequestId":"REQ-1","TaskId":"TASK-42"}'

                class Resp:
                    def __enter__(self_inner):
                        return self_inner

                    def __exit__(self_inner, *exc):
                        return False

                    def read(self_inner):
                        return body

                return Resp()

        cfg_file = self.base / "esa.json"
        cfg_file.write_text('{"accessKeyId":"LTAI_TEST","accessKeySecret":"SEC_TEST"}', encoding="utf-8")
        with mock.patch.dict(os.environ, {"ALIYUN_ESA_CONFIG_FILE": str(cfg_file)}, clear=False):
            os.environ.pop("ALIYUN_ESA_SITE_ID", None)
            with mock.patch("urllib.request.build_opener", return_value=FakeOpener()):
                self.assertTrue(pub.purge_aliyun_esa_cache("site"))
                self.assertTrue(pub.purge_aliyun_esa_cache("media"))

        self.assertEqual(len(calls), 4)
        self.assertEqual(calls[0][2], "ListSites")
        self.assertIn("ACS3-HMAC-SHA256 Credential=LTAI_TEST,", calls[0][3])
        self.assertEqual(calls[1][2], "PurgeCaches")
        self.assertIn("SiteId=987654", calls[1][0])
        self.assertIn("Type=purgeall", calls[1][0])
        self.assertEqual(calls[3][2], "PurgeCaches")
        self.assertIn("Type=directory", calls[3][0])


if __name__ == "__main__":
    unittest.main()
