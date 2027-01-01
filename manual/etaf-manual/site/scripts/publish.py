#!/usr/bin/env python3
"""Build/publish etaf.top, preserving installed-package download URLs.

Default: build the site and deploy it. --packages DIR combines the site with a
validated workspace package release. --packages-only DIR leaves site pages alone.
--pages-only DIR regenerates the archive pages from an already published archive.
ETAF_TOP_ROOT=lightos (default) uses the existing SSH hop; direct uses ETAF_TOP_HOST
(default root@aliyun-hk). ETAF_TOP_KEEP defaults to 5. No SSH or web-server
configuration is modified. Authentication is noninteractive.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import uuid

SITE = Path(__file__).resolve().parents[1]
REPOSITORY = SITE.parent


def tools_directory(repository):
    """Return the directory that owns the shared archive scripts.

    A package inside a shared container borrows them from the container root; a
    standalone clone of the manual keeps its own copies.
    """
    for candidate in (repository, *repository.parents):
        if (candidate / "workspace.json").is_file():
            return candidate / "scripts"
    return repository / "scripts"


TOOLS = tools_directory(REPOSITORY)


def remote(command, **kwargs):
    host = os.environ.get("ETAF_TOP_HOST", "root@aliyun-hk")
    route = os.environ.get("ETAF_TOP_ROOT", "lightos")
    if route not in ("lightos", "direct") or not re.fullmatch(r"[A-Za-z0-9_@.:-]+", host) or host.startswith("-"):
        raise ValueError("Invalid ETAF_TOP_ROOT or ETAF_TOP_HOST")
    ssh = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", host, command]
    if route == "lightos":
        ssh = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "lightos", shlex.join(ssh)]
    # The payload crosses two hops to reach the archive host: an 18 MB set of
    # tarballs made a deployment finish just after the old ten-minute limit, and
    # the timeout then reported a failure for an archive that was serving.
    return subprocess.run(ssh, check=True, timeout=1800, **kwargs)


def add_tree(archive, directory, prefix="", skip=()):
    """Send regular generated files only; never follow resource symlinks.

    SKIP names files the archive already serves byte for byte.  The deployer
    inherits untouched tarballs from the previous release, so sending them again
    only spends the upload, which is the slowest part of a publication.
    """
    for path in sorted(directory.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"Publication input cannot be a symlink: {path}")
        if path.is_file():
            if path.name in skip:
                continue
            archive.add(path, arcname=prefix + path.relative_to(directory).as_posix(), recursive=False)
        elif not path.is_dir():
            raise ValueError(f"Publication input is not a regular file: {path}")


# Page generation is one module so it can run without a release workspace: a
# published archive regenerates its own presentation (see --pages-only).
sys.path.insert(0, str(SITE / "scripts"))
import archive_pages


def pages_source(destination, source):
    """Copy an already public archive so archive_pages can rewrite its presentation.

    A pages-only publication cannot introduce package bytes: the manifest and
    every indexed tarball must verify first. Older tarballs stay in the previous
    release and the deployer carries them forward unchanged.
    """
    sys.path.insert(0, str(TOOLS))
    import package_archive
    manifest = package_archive.verify(source)
    destination.mkdir()
    for name in ("manifest.json", "archive-contents",
                 *(item["file"] for item in manifest["packages"])):
        shutil.copyfile(source / name, destination / name)


def published_digests(url="https://etaf.top/packages/manifest.json", timeout=30):
    """Return {file: sha256} for the archive URL serves, or {} when unreadable.

    An unreadable manifest means nothing is reused: the deployment then behaves
    exactly as it did before the manifest was consulted.
    """
    from urllib.request import ProxyHandler, build_opener
    try:
        opener = build_opener(ProxyHandler({}))
        with opener.open(url, timeout=timeout) as response:
            manifest = json.loads(response.read())
    except Exception:
        return {}
    return {item["file"]: item["sha256"] for item in manifest.get("packages", ())}


def published_native_manifest(url="https://etaf.top/native/manifest.json", timeout=30):
    """Return the currently published native manifest dict, or None when unreadable."""
    from urllib.request import ProxyHandler, build_opener
    try:
        opener = build_opener(ProxyHandler({}))
        with opener.open(url, timeout=timeout) as response:
            return json.loads(response.read())
    except Exception:
        return None


def published_native_digests(url="https://etaf.top/native/manifest.json", timeout=30):
    """Return {relpath: sha256} for hosted native binaries, or {} when unreadable."""
    manifest = published_native_manifest(url=url, timeout=timeout)
    if not isinstance(manifest, dict):
        return {}
    return {item["path"]: item["sha256"] for item in manifest.get("artifacts", ())}


def published_media_manifest(url="https://etaf.top/media/manifest.json", timeout=30):
    """Return the currently published media manifest dict, or None when unreadable."""
    from urllib.request import ProxyHandler, build_opener
    try:
        opener = build_opener(ProxyHandler({}))
        with opener.open(url, timeout=timeout) as response:
            return json.loads(response.read())
    except Exception:
        return None


def published_media_digests(url="https://etaf.top/media/manifest.json", timeout=30):
    """Return {relpath: sha256} for hosted media assets, or {} when unreadable."""
    manifest = published_media_manifest(url=url, timeout=timeout)
    if not isinstance(manifest, dict):
        return {}
    return {item["path"]: item["sha256"] for item in manifest.get("assets", ())}


def already_served(directory, served):
    """Return the relative POSIX paths in DIRECTORY whose bytes SERVED already carries."""
    reused = set()
    for name, digest in served.items():
        path = directory / name
        if path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest() == digest:
            reused.add(name)
    return reused


def load_native_release():
    """Load the shared workspace native-release helper for manifest enrichment."""
    import importlib.util
    tool = TOOLS / "native-release.py"
    if not tool.is_file():
        return None
    spec = importlib.util.spec_from_file_location("native_release", tool)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _load_aliyun_esa_credentials():
    """Load Alibaba Cloud ESA credentials from env or local 0600 JSON config."""
    ak = os.environ.get("ALIYUN_ESA_ACCESS_KEY_ID", "").strip()
    sk = os.environ.get("ALIYUN_ESA_ACCESS_KEY_SECRET", "").strip()
    site_id = os.environ.get("ALIYUN_ESA_SITE_ID", "").strip()
    site_name = os.environ.get("ALIYUN_ESA_SITE_NAME", "").strip() or "etaf.top"
    endpoint = os.environ.get("ALIYUN_ESA_ENDPOINT", "").strip() or "esa.cn-hangzhou.aliyuncs.com"
    cfg_path = Path(
        os.environ.get(
            "ALIYUN_ESA_CONFIG_FILE",
            str(Path.home() / ".pi/agent/local/skills/etaf-sponsor/aliyun-esa.json"),
        )
    )
    if (not ak or not sk) and cfg_path.is_file():
        try:
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            ak = ak or str(cfg.get("accessKeyId") or cfg.get("access_key_id") or "").strip()
            sk = sk or str(cfg.get("accessKeySecret") or cfg.get("access_key_secret") or "").strip()
            site_id = site_id or str(cfg.get("siteId") or cfg.get("site_id") or "").strip()
            site_name = str(cfg.get("siteName") or cfg.get("site_name") or site_name).strip() or "etaf.top"
            endpoint = str(cfg.get("endpoint") or endpoint).strip() or "esa.cn-hangzhou.aliyuncs.com"
        except Exception:
            pass
    return ak, sk, site_id, site_name, endpoint


def _acs3_request(endpoint, action, method, query_params, ak, sk, timeout=30):
    """Execute a signed Alibaba Cloud OpenAPI V3 (ACS3-HMAC-SHA256) request."""
    import hmac
    from urllib.parse import quote
    from urllib.request import ProxyHandler, Request, build_opener

    canonical_qs = "&".join(
        f"{quote(str(k), safe='-_.~')}={quote(str(v), safe='-_.~')}"
        for k, v in sorted(query_params.items())
    )
    body = b""
    body_hash = hashlib.sha256(body).hexdigest()
    date_str = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    nonce = uuid.uuid4().hex
    signed_headers = {
        "host": endpoint,
        "x-acs-action": action,
        "x-acs-content-sha256": body_hash,
        "x-acs-date": date_str,
        "x-acs-signature-nonce": nonce,
        "x-acs-version": "2024-09-10",
    }
    keys = sorted(signed_headers.keys())
    canonical_hdrs = "".join(f"{k}:{signed_headers[k]}\n" for k in keys)
    signed_hdrs_str = ";".join(keys)
    canonical_req = f"{method}\n/\n{canonical_qs}\n{canonical_hdrs}\n{signed_hdrs_str}\n{body_hash}"
    str_to_sign = "ACS3-HMAC-SHA256\n" + hashlib.sha256(canonical_req.encode("utf-8")).hexdigest()
    sig = hmac.new(sk.encode("utf-8"), str_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()
    headers = {
        **signed_headers,
        "Authorization": f"ACS3-HMAC-SHA256 Credential={ak},SignedHeaders={signed_hdrs_str},Signature={sig}",
        "User-Agent": "etaf-site-publish/1.0",
    }
    url = f"https://{endpoint}/" + (f"?{canonical_qs}" if canonical_qs else "")
    req = Request(url, data=body if method == "POST" else None, headers=headers, method=method)
    opener = build_opener(ProxyHandler({}))
    with opener.open(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8", "replace"))


def purge_aliyun_esa_cache(mode, timeout=30):
    """Purge Alibaba Cloud ESA edge cache via OpenAPI 2024-09-10 PurgeCaches."""
    ak, sk, site_id, site_name, endpoint = _load_aliyun_esa_credentials()
    if not ak or not sk:
        return False
    try:
        if not site_id:
            listed = _acs3_request(
                endpoint,
                "ListSites",
                "GET",
                {"SiteName": site_name, "SiteSearchType": "exact"},
                ak,
                sk,
                timeout=timeout,
            )
            sites = listed.get("Sites") or []
            matched = next((s for s in sites if s.get("SiteName") == site_name), sites[0] if sites else None)
            if not matched or not matched.get("SiteId"):
                print(f"Warning: Alibaba Cloud ESA site {site_name!r} not found in ListSites", file=sys.stderr)
                return False
            site_id = str(matched["SiteId"])

        if mode in ("packages", "native", "media"):
            purge_type = "directory"
            content = {"Directories": [f"https://{site_name}/{mode}/"]}
        else:
            purge_type = "purgeall"
            content = {"PurgeAll": True}

        res = _acs3_request(
            endpoint,
            "PurgeCaches",
            "POST",
            {
                "SiteId": site_id,
                "Type": purge_type,
                "Content": json.dumps(content, separators=(",", ":")),
            },
            ak,
            sk,
            timeout=timeout,
        )
        task_id = res.get("TaskId")
        if task_id:
            print(f"Purged Alibaba Cloud ESA cache for {site_name} (site_id={site_id}, mode={mode}, task_id={task_id})")
            return True
        print(f"Warning: Alibaba Cloud ESA PurgeCaches unexpected response: {res}", file=sys.stderr)
        return False
    except Exception as error:
        print(f"Warning: Alibaba Cloud ESA cache purge failed ({error}); edge PoPs will refresh on TTL expiry", file=sys.stderr)
        return False


def purge_cloudflare_cache(mode, timeout=30):
    """Purge Cloudflare edge cache after switching current when credentials are configured.

    Reads CLOUDFLARE_API_TOKEN and CLOUDFLARE_ZONE_ID from the environment.
    Never fails an already-switched deployment: logs a warning instead so
    operators know edge PoPs may serve cached pages until TTL expiry.
    """
    token = os.environ.get("CLOUDFLARE_API_TOKEN", "").strip()
    zone_id = os.environ.get("CLOUDFLARE_ZONE_ID", "").strip()
    if not token or not zone_id:
        return False
    from urllib.request import Request, urlopen
    url = f"https://api.cloudflare.com/client/v4/zones/{zone_id}/purge_cache"
    req = Request(
        url,
        data=json.dumps({"purge_everything": True}).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": "etaf-site-publish/1.0",
        },
        method="POST",
    )
    try:
        with urlopen(req, timeout=timeout) as resp:
            payload = json.loads(resp.read().decode("utf-8", "replace"))
        if payload.get("success"):
            print(f"Purged Cloudflare edge cache for zone {zone_id} ({mode})")
            return True
        print(f"Warning: Cloudflare cache purge returned errors: {payload.get('errors')}", file=sys.stderr)
        return False
    except Exception as error:
        print(f"Warning: Cloudflare cache purge failed ({error}); edge PoPs will refresh on TTL expiry", file=sys.stderr)
        return False


def purge_edge_cache(mode, timeout=30):
    """Purge configured edge CDN cache (Alibaba Cloud ESA and/or Cloudflare)."""
    esa_ok = purge_aliyun_esa_cache(mode, timeout=timeout)
    cf_ok = purge_cloudflare_cache(mode, timeout=timeout)
    if not esa_ok and not cf_ok:
        print(
            "Edge cache purge skipped (configure ~/.pi/agent/local/skills/etaf-sponsor/aliyun-esa.json "
            "or ALIYUN_ESA_ACCESS_KEY_ID / ALIYUN_ESA_ACCESS_KEY_SECRET to auto-purge ESA on publish)"
        )
    return esa_ok or cf_ok


def publish(args):
    package_input = args.packages_only or args.packages
    pages_input = args.pages_only
    native_input = args.native_only
    native_pages_only = args.native_pages_only
    native_mode = bool(native_input or native_pages_only)
    media_input = args.media_only
    media_pages_only = args.media_pages_only
    media_mode = bool(media_input or media_pages_only)
    archive_input = package_input or pages_input
    mode = ("native" if native_mode else
            "media" if media_mode else
            "packages" if pages_input or args.packages_only else
            "combined" if args.packages else "site")
    keep = int(os.environ.get("ETAF_TOP_KEEP", "5"))
    if keep < 2:
        raise ValueError("ETAF_TOP_KEEP must retain at least two releases")
    with tempfile.TemporaryDirectory(prefix="etaf-top-") as temporary:
        work = Path(temporary)
        if native_pages_only:
            remote_manifest = published_native_manifest()
            if not isinstance(remote_manifest, dict) or not remote_manifest.get("artifacts"):
                raise ValueError("Could not read currently published https://etaf.top/native/manifest.json")
            native_release = load_native_release()
            if native_release is None:
                raise ValueError("scripts/native-release.py is required for --native-pages-only")
            enriched = native_release.enrich_index_manifest(remote_manifest)
            errs = native_release.validate_index_manifest(enriched, allow_missing=True)
            if errs:
                raise ValueError("Enriched native manifest invalid: " + "; ".join(errs))
            (work / "native").mkdir()
            (work / "native" / "manifest.json").write_text(
                json.dumps(enriched, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            native_report = archive_pages.native_pages(work / "native", manifest=enriched)
            print(f"Native index page for {native_report['modules']} module(s), "
                  f"{native_report['artifacts']} artifact(s) (metadata + page only)")
        elif native_input:
            subprocess.run([sys.executable, str(TOOLS / "native-release.py"),
                            "verify", "--stage", str(native_input.resolve())],
                           check=True, timeout=120)
            shutil.copytree(native_input.resolve(), work / "native")
            local_manifest = json.loads((work / "native" / "manifest.json").read_text(encoding="utf-8"))
            remote_manifest = published_native_manifest()
            merged_artifacts = {}
            merged_modules = {}
            if isinstance(remote_manifest, dict):
                merged_modules.update(remote_manifest.get("modules") or {})
                for item in remote_manifest.get("artifacts", ()):
                    merged_artifacts[item["path"]] = dict(item)
            merged_modules.update(local_manifest.get("modules") or {})
            for item in local_manifest.get("artifacts", ()):
                prev = merged_artifacts.get(item["path"], {})
                merged_artifacts[item["path"]] = {**prev, **item}
            page_manifest = {"schema": 1, "artifacts": list(merged_artifacts.values())}
            if merged_modules:
                page_manifest["modules"] = merged_modules
            native_release = load_native_release()
            if native_release is not None:
                page_manifest = native_release.enrich_index_manifest(page_manifest)
                # Keep uploaded staged manifest enriched with module catalog metadata too.
                local_enriched = native_release.enrich_index_manifest(local_manifest)
                (work / "native" / "manifest.json").write_text(
                    json.dumps(local_enriched, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            native_report = archive_pages.native_pages(work / "native", manifest=page_manifest)
            print(f"Native index page for {native_report['modules']} module(s), "
                  f"{native_report['artifacts']} artifact(s)")
        elif media_pages_only:
            remote_manifest = published_media_manifest()
            if not isinstance(remote_manifest, dict) or not isinstance(remote_manifest.get("assets"), list):
                raise ValueError("Could not read currently published https://etaf.top/media/manifest.json")
            (work / "media").mkdir()
            (work / "media" / "manifest.json").write_text(
                json.dumps(remote_manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            media_report = archive_pages.media_pages(work / "media", manifest=remote_manifest)
            print(f"Media index page for {media_report['namespaces']} namespace(s), "
                  f"{media_report['assets']} asset(s) (page only)")
        elif media_input:
            import importlib.util
            deploy_spec = importlib.util.spec_from_file_location("deploy_release", SITE / "scripts/deploy-release.py")
            deploy_mod = importlib.util.module_from_spec(deploy_spec)
            sys.path.insert(0, str(TOOLS))
            deploy_spec.loader.exec_module(deploy_mod)
            local_manifest = deploy_mod.media_assets(media_input.resolve())
            shutil.copytree(media_input.resolve(), work / "media")
            remote_manifest = published_media_manifest()
            merged_assets = {}
            if isinstance(remote_manifest, dict):
                for item in remote_manifest.get("assets", ()):
                    merged_assets[item["path"]] = dict(item)
            for item in local_manifest.get("assets", ()):
                merged_assets[item["path"]] = dict(item)
            page_manifest = {"schema": 1, "assets": sorted(merged_assets.values(), key=lambda a: a["path"])}
            media_report = archive_pages.media_pages(work / "media", manifest=page_manifest)
            print(f"Media index page for {media_report['namespaces']} namespace(s), "
                  f"{media_report['assets']} asset(s)")
        elif package_input:
            # This command rejects partial/stale evidence and developer archives,
            # then copies an explicit public allowlist. Logs stay on this host.
            subprocess.run([sys.executable, str(TOOLS / "package-release.py"),
                            "stage", "--directory", str(package_input.resolve()),
                            "--output", str(work / "packages")], check=True, timeout=120)
        elif pages_input:
            pages_source(work / "packages", pages_input.resolve())
        if not args.no_build and not (args.packages_only or pages_input or native_mode or media_mode):
            subprocess.run(["npm", "run", "build"], cwd=SITE, check=True, timeout=600)
        if args.build_only:
            print(f"Built {SITE / 'dist'}")
            return
        if mode not in ("packages", "native", "media") and not (SITE / "dist/index.html").is_file():
            raise ValueError("Site build is missing; run without --no-build")
        if mode not in ("packages", "native", "media") and (SITE / "dist/packages").exists():
            raise ValueError("dist/packages is reserved; supply a validated --packages release instead")
        if mode not in ("packages", "native", "media") and (SITE / "dist/native").exists():
            raise ValueError("dist/native is reserved; supply a validated --native-only directory instead")
        if mode not in ("packages", "native", "media") and (SITE / "dist/media").exists():
            raise ValueError("dist/media is reserved; supply a validated --media-only directory instead")
        if archive_input:
            report = archive_pages.archive_pages(work / "packages")
            if report["unplaced"]:
                raise ValueError("no section places " + ", ".join(report["unplaced"])
                                 + ": add each one to GROUPS in site/scripts/archive_pages.py")
            print(f"Archive pages for {report['packages']} packages; newest change "
                  f"{report['updated'] or 'not recorded'}")
        payload = work / "payload.tgz"
        with tarfile.open(payload, "w:gz") as archive:
            if mode not in ("packages", "native", "media"):
                add_tree(archive, SITE / "dist")
            if archive_input:
                served = published_digests()
                reused = already_served(work / "packages", served)
                add_tree(archive, work / "packages", "packages/", skip=reused)
                if reused:
                    total = sum(1 for item in (work / "packages").iterdir() if item.is_file())
                    print(f"Sending {total - len(reused)} of {total} file(s); "
                          f"{len(reused)} already served")
            if native_mode:
                served = published_native_digests()
                reused = already_served(work / "native", served)
                for path in sorted((work / "native").rglob("*")):
                    if path.is_symlink():
                        raise ValueError(f"Publication input cannot be a symlink: {path}")
                    if path.is_file():
                        rel = path.relative_to(work / "native").as_posix()
                        if rel in reused:
                            continue
                        archive.add(path, arcname="native/" + rel, recursive=False)
                if reused:
                    print(f"Reusing {len(reused)} native artifact(s) already served")
            if media_mode:
                served = published_media_digests()
                reused = already_served(work / "media", served)
                sent = 0
                for path in sorted((work / "media").rglob("*")):
                    if path.is_symlink():
                        raise ValueError(f"Publication input cannot be a symlink: {path}")
                    if path.is_file():
                        rel = path.relative_to(work / "media").as_posix()
                        if rel in reused:
                            continue
                        archive.add(path, arcname="media/" + rel, recursive=False)
                        sent += 1
                print(f"Sending {sent} media file(s); {len(reused)} already served")
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + uuid.uuid4().hex[:8]
        staging = remote("mktemp -d /tmp/etaf-top.XXXXXXXX", capture_output=True, text=True).stdout.strip()
        if not re.fullmatch(r"/tmp/etaf-top\.[A-Za-z0-9]+", staging):
            raise ValueError("Remote did not return a safe upload directory")
        try:
            files = {"payload.tgz": payload,
                     "deploy-release.py": SITE / "scripts/deploy-release.py",
                     "package_archive.py": TOOLS / "package_archive.py"}
            for name, source in files.items():
                with source.open("rb") as stream:
                    remote("cat > " + shlex.quote(staging + "/" + name), stdin=stream)
            verify_url = os.environ.get("ETAF_TOP_VERIFY_URL", "https://cn.etaf.top")
            command = ["python3", staging + "/deploy-release.py", "--archive", staging + "/payload.tgz",
                       "--release", stamp, "--mode", mode, "--keep", str(keep),
                       "--verify-url", verify_url]
            try:
                remote(shlex.join(command))
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                print("Deployment did not confirm success; reading current without changing it", file=sys.stderr)
                remote("readlink /srv/etaf.top/current")
                raise
            current = remote("readlink /srv/etaf.top/current", capture_output=True, text=True).stdout.strip()
            if current != "/srv/etaf.top/releases/" + stamp:
                raise ValueError(f"A different release is current after deployment: {current}")
            purge_edge_cache(mode)
            if archive_input:
                # The deployer proves served bytes; this proves the pages say
                # what the manifest means, so a grouping mistake cannot ship.
                checked = subprocess.run(
                    [sys.executable, str(SITE / "scripts/check-archive.py"),
                     "--archive", "https://etaf.top/packages/"],
                    capture_output=True, text=True, timeout=120)
                print(checked.stdout.strip())
                if checked.returncode:
                    raise ValueError(f"Published pages do not match the manifest:\n{checked.stdout}")
            if native_mode:
                checked = subprocess.run(
                    [sys.executable, str(SITE / "scripts/check-archive.py"),
                     "--native", "https://etaf.top/native/"],
                    capture_output=True, text=True, timeout=120)
                print(checked.stdout.strip())
                if checked.returncode:
                    raise ValueError(f"Published native page does not match manifest:\n{checked.stdout}")
            if media_mode:
                checked = subprocess.run(
                    [sys.executable, str(SITE / "scripts/check-archive.py"),
                     "--media", "https://etaf.top/media/"],
                    capture_output=True, text=True, timeout=120)
                print(checked.stdout.strip())
                if checked.returncode:
                    raise ValueError(f"Published media manifest check failed:\n{checked.stdout}")
            print(f"Published https://etaf.top ({mode}, release {stamp}); current read back")
        finally:
            try:
                remote("rm -rf -- " + shlex.quote(staging))
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
                print(f"Upload cleanup failed; private staging remains at {staging}: {error}", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    build = parser.add_mutually_exclusive_group()
    build.add_argument("--build-only", action="store_true")
    build.add_argument("--no-build", action="store_true")
    build.add_argument("--purge-only", action="store_true",
                       help="Purge edge CDN cache (Alibaba Cloud ESA / Cloudflare) without building or uploading")
    packages = parser.add_mutually_exclusive_group()
    packages.add_argument("--packages", type=Path, help="Publish site and validated package archive together")
    packages.add_argument("--packages-only", type=Path, help="Publish packages without rebuilding/changing site pages")
    packages.add_argument("--pages-only", type=Path,
                          help="Regenerate archive pages from an already published archive; package bytes stay unchanged")
    packages.add_argument("--native-only", type=Path,
                          help="Publish verified prebuilt native modules under native/ without changing site or packages")
    packages.add_argument("--native-pages-only", action="store_true",
                          help="Enrich published native/manifest.json metadata and regenerate native/index.html without re-uploading binaries")
    packages.add_argument("--media-only", type=Path,
                          help="Publish verified showcase media under media/ without changing site, packages or native")
    packages.add_argument("--media-pages-only", action="store_true",
                          help="Regenerate media/index.html from published media/manifest.json without re-uploading assets")
    args = parser.parse_args()
    if args.build_only and (args.packages or args.packages_only or args.pages_only
                            or args.native_only or args.native_pages_only
                            or args.media_only or args.media_pages_only):
        parser.error("--build-only cannot publish packages, archive pages, native artifacts or media")
    if args.purge_only:
        if not purge_edge_cache("site"):
            raise ValueError("Edge cache purge failed or credentials not configured")
        return
    publish(args)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        print(f"error=publish\nhint={error}", file=sys.stderr)
        sys.exit(1)
