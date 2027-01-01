from __future__ import annotations

import base64
import importlib.util
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import unittest

MANUAL_ROOT = Path(__file__).resolve().parents[2]
REPO_ROOT = MANUAL_ROOT.parents[1]
SPONSORS_SCRIPT = MANUAL_ROOT / "site" / "scripts" / "sponsors.py"
SYNC_DOCS_SCRIPT = REPO_ROOT / "scripts" / "sync-generated-docs.py"

# 1x1 transparent PNG
TINY_PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
)


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(mod)
    return mod


sponsors_mod = load_module("etaf_sponsors_cli", SPONSORS_SCRIPT)
sync_docs_mod = load_module("etaf_sync_docs", SYNC_DOCS_SCRIPT) if SYNC_DOCS_SCRIPT.is_file() else None


class SponsorsToolTest(unittest.TestCase):
    def test_committed_registry_validates_cleanly(self):
        data = sponsors_mod.load_registry()
        errs = sponsors_mod.validate_registry(data, public_dir=MANUAL_ROOT / "site" / "public")
        self.assertEqual(errs, [])

        # Every official archived app and game in release-dependencies.json must be selectable in survey_apps
        rel_deps = json.loads((REPO_ROOT / "release-dependencies.json").read_text(encoding="utf-8"))
        ws = json.loads((REPO_ROOT / "workspace.json").read_text(encoding="utf-8"))
        survey_ids = {item["id"] for item in data.get("survey_apps", [])}
        for pkg_name in rel_deps.get("packages", {}):
            role = (ws.get("packages", {}).get(pkg_name) or {}).get("role")
            if role in ("application", "game", "manual"):
                self.assertIn(pkg_name, survey_ids, f"Archived official {role} {pkg_name!r} missing from survey_apps")

    def test_validation_rejects_unsafe_urls_private_email_and_svg_avatars(self):
        bad = {
            "schema": 1,
            "sponsors": [
                {
                    "id": "s1",
                    "name": "BadActor",
                    "kind": "brand",
                    "tier": "patron",
                    "channel": "direct",
                    "url": "http://insecure.example.com",
                    "github": "https://bit.ly/short",
                    "avatar": "/sponsor/avatars/bad.svg",
                    "email": "leak@example.com",
                    "status": "active",
                    "public": True,
                }
            ],
        }
        errs = sponsors_mod.validate_registry(bad)
        joined = "\n".join(errs)
        self.assertIn("https://", joined)
        self.assertIn("shortener", joined)
        self.assertIn("SVG", joined)
        self.assertIn("email", joined)

    def test_upsert_accumulates_amount_and_promotes_tier(self):
        data = {
            "schema": 1,
            "tiers": [
                {"id": "coffee", "amount_cny": 15, "min_cny": 1},
                {"id": "supporter", "amount_cny": 30, "min_cny": 30},
                {"id": "patron", "amount_cny": 100, "min_cny": 100},
            ],
            "sponsors": [],
        }
        first, act1 = sponsors_mod.upsert_sponsor(
            data,
            {
                "name": "Alice",
                "amount_cny": 30,
                "url": "https://alice.example.com",
                "using_apps": ["etaf-md"],
            },
        )
        self.assertEqual(act1, "added")
        self.assertEqual(first["tier"], "supporter")
        self.assertEqual(first["featured"], False)

        second, act2 = sponsors_mod.upsert_sponsor(
            data,
            {
                "name": "Alice",
                "amount_cny": 80,
                "url": "https://alice.example.com/",
                "using_apps": ["etaf-org", "etaf-md"],
                "tagline": "Emacs tooling",
            },
        )
        self.assertEqual(act2, "updated")
        self.assertEqual(len(data["sponsors"]), 1)
        self.assertEqual(second["amount_cny"], 110)
        self.assertEqual(second["tier"], "patron")
        self.assertEqual(second["featured"], True)
        self.assertEqual(second["using_apps"], ["etaf-md", "etaf-org"])

    def test_github_markdown_matches_sync_docs_renderer(self):
        sample = {
            "schema": 1,
            "payment": {"afdian_url": "https://afdian.com/a/emacs-taf"},
            "sponsors": [
                {
                    "id": "p1",
                    "name": "Craft Studio",
                    "kind": "brand",
                    "tier": "patron",
                    "amount_cny": 200,
                    "url": "https://craft.example.org",
                    "github": "https://github.com/craft-studio",
                    "tagline": "Developer tools",
                    "built_project": {
                        "name": "etaf-notes",
                        "url": "https://github.com/craft-studio/etaf-notes",
                    },
                    "since": "2026-12-30",
                    "status": "active",
                    "public": True,
                    "featured": True,
                },
                {
                    "id": "s1",
                    "name": "Bob",
                    "kind": "individual",
                    "tier": "supporter",
                    "amount_cny": 30,
                    "url": "https://bob.example.org",
                    "since": "2026-12-31",
                    "status": "active",
                    "public": True,
                    "featured": False,
                },
                {
                    "id": "a1",
                    "name": "Secret",
                    "kind": "individual",
                    "tier": "patron",
                    "amount_cny": 500,
                    "status": "active",
                    "public": False,
                },
            ],
        }
        for lang in ("en", "zh"):
            rendered = sponsors_mod.render_github_markdown(sample, lang=lang)
            self.assertIn("[Craft Studio](https://craft.example.org)", rendered)
            self.assertIn("[etaf-notes](https://github.com/craft-studio/etaf-notes)", rendered)
            self.assertIn("[Bob](https://bob.example.org)", rendered)
            self.assertNotIn("Secret", rendered)
            self.assertNotIn("afdian.com", rendered)
            if sync_docs_mod is not None:
                synced = sync_docs_mod.render_root_sponsors({"sponsors": sample}, lang)
                self.assertEqual(rendered, synced)

    def test_private_feedback_log_has_0600_mode_and_avatar_transcodes(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            log_file = tmp_path / "private-feedback.jsonl"
            sponsors_mod.append_private_feedback({"code": "ETAF-2345", "email": "x@example.org"}, log_path=log_file)
            mode = stat.S_IMODE(os.stat(log_file).st_mode)
            self.assertEqual(mode, 0o600)
            lines = log_file.read_text(encoding="utf-8").strip().splitlines()
            self.assertEqual(json.loads(lines[0])["code"], "ETAF-2345")

            src_png = tmp_path / "in.png"
            src_png.write_bytes(TINY_PNG)
            out_dir = tmp_path / "avatars"
            rel = sponsors_mod.cache_avatar("test-sponsor", avatar_file=src_png, avatar_dir=out_dir)
            self.assertTrue(rel.startswith("https://etaf.top/media/sponsor/avatars/test-sponsor."))
            self.assertTrue((out_dir / Path(rel).name).is_file())


if __name__ == "__main__":
    unittest.main()
