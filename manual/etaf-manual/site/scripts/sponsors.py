#!/usr/bin/env python3
"""Manage ETAF sponsor records, Worker reconciliation approvals and GitHub sync.

Single source of truth:
  manual/etaf-manual/site/src/data/sponsors.json

Private feedback (emails, anonymous or private suggestions) is NEVER written to
the public repository; it is stored under ~/.pi/agent/local/etaf-sponsors/ with
0600 permissions.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlparse
from urllib.request import Request, urlopen

SITE = Path(__file__).resolve().parents[1]
REPO_ROOT = SITE.parents[2]
DEFAULT_DATA_FILE = SITE / "src" / "data" / "sponsors.json"
DEFAULT_AVATAR_DIR = Path.home() / ".pi" / "agent" / "local" / "etaf-sponsors" / "media-stage" / "sponsor" / "avatars"
MEDIA_BASE_URL = "https://etaf.top/media"
DEFAULT_PRIVATE_LOG = Path.home() / ".pi" / "agent" / "local" / "etaf-sponsors" / "private-feedback.jsonl"
DEFAULT_TOKEN_FILE = Path.home() / ".pi" / "agent" / "local" / "skills" / "etaf-sponsor" / "admin-token"
DEFAULT_API_BASE = "https://etaf.top/api/sponsor"

ALLOWED_KINDS = ("individual", "brand", "project")
ALLOWED_TIERS = ("coffee", "supporter", "patron")
ALLOWED_CADENCES = ("once", "monthly")
ALLOWED_CHANNELS = ("direct", "wechat", "alipay", "card", "creem", "invite", "afdian", "github", "stripe")
ALLOWED_STATUSES = ("active", "past")
DISALLOWED_SHORTENERS = {"bit.ly", "t.cn", "tinyurl.com", "goo.gl", "dwz.cn", "url.cn", "is.gd"}


def load_registry(path: Path = DEFAULT_DATA_FILE) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def save_registry(data: dict, path: Path = DEFAULT_DATA_FILE) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def resolve_tier(amount_cny: int, tiers: list[dict] | None = None) -> str:
    n = int(amount_cny or 0)
    if tiers:
        for tier in sorted(tiers, key=lambda t: int(t.get("min_cny", 0)), reverse=True):
            if n >= int(tier.get("min_cny", 0)):
                return str(tier["id"])
    if n >= 100:
        return "patron"
    if n >= 30:
        return "supporter"
    return "coffee"


def validate_https_url(url: str, field: str) -> str:
    clean = (url or "").strip()
    if not clean:
        return ""
    parsed = urlparse(clean)
    host = (parsed.hostname or "").lower()
    if parsed.scheme != "https":
        raise ValueError(f"{field} must use https:// (got {clean!r})")
    if not host or "." not in host or host == "localhost" or re.fullmatch(r"\d+\.\d+\.\d+\.\d+", host):
        raise ValueError(f"{field} must use a public hostname (got {clean!r})")
    if host in DISALLOWED_SHORTENERS:
        raise ValueError(f"{field} cannot use a URL shortener ({host})")
    return clean


def slugify(text: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", (text or "").lower()).strip("-")
    return slug[:36] or "sponsor"


def validate_registry(data: dict, public_dir: Path | None = None) -> list[str]:
    errors: list[str] = []
    if data.get("schema") != 1:
        errors.append(f"unsupported schema: {data.get('schema')!r}")
    seen_ids: set[str] = set()
    for idx, item in enumerate(data.get("sponsors") or ()):
        prefix = f"sponsors[{idx}]"
        sid = str(item.get("id") or "").strip()
        if not sid:
            errors.append(f"{prefix}: missing id")
        elif sid in seen_ids:
            errors.append(f"{prefix}: duplicate id {sid!r}")
        else:
            seen_ids.add(sid)

        if item.get("public", True) and not str(item.get("name") or "").strip():
            errors.append(f"{prefix} ({sid}): public sponsor requires name")
        if item.get("kind", "individual") not in ALLOWED_KINDS:
            errors.append(f"{prefix} ({sid}): invalid kind {item.get('kind')!r}")
        if item.get("tier", "coffee") not in ALLOWED_TIERS:
            errors.append(f"{prefix} ({sid}): invalid tier {item.get('tier')!r}")
        if item.get("channel", "direct") not in ALLOWED_CHANNELS:
            errors.append(f"{prefix} ({sid}): invalid channel {item.get('channel')!r}")
        if item.get("cadence", "once") not in ALLOWED_CADENCES:
            errors.append(f"{prefix} ({sid}): invalid cadence {item.get('cadence')!r}")
        if item.get("status", "active") not in ALLOWED_STATUSES:
            errors.append(f"{prefix} ({sid}): invalid status {item.get('status')!r}")
        if "email" in item:
            errors.append(f"{prefix} ({sid}): private field 'email' must not appear in public sponsors.json")

        for field in ("url", "github"):
            try:
                validate_https_url(str(item.get(field) or ""), f"{prefix}.{field}")
            except ValueError as exc:
                errors.append(str(exc))

        avatar = str(item.get("avatar") or "").strip()
        if avatar:
            is_hosted_media = avatar.startswith(f"{MEDIA_BASE_URL}/sponsor/")
            is_local_public = avatar.startswith("/sponsor/avatars/")
            if not (is_hosted_media or is_local_public):
                errors.append(
                    f"{prefix} ({sid}): avatar must be self-hosted under {MEDIA_BASE_URL}/sponsor/ "
                    f"(via scripts/media-publish.py), got {avatar!r}"
                )
            elif avatar.lower().endswith(".svg"):
                errors.append(f"{prefix} ({sid}): avatar must be rasterized (webp/png), never raw SVG")
            elif is_local_public and public_dir is not None:
                disk_path = public_dir / avatar.lstrip("/")
                if not disk_path.is_file():
                    errors.append(f"{prefix} ({sid}): avatar file missing at {disk_path}")

        built = item.get("built_project")
        if isinstance(built, dict) and built:
            try:
                validate_https_url(str(built.get("url") or ""), f"{prefix}.built_project.url")
            except ValueError as exc:
                errors.append(str(exc))

    for idx, proj in enumerate(data.get("community_projects") or ()):
        if not str(proj.get("name") or "").strip():
            errors.append(f"community_projects[{idx}]: missing name")
        try:
            url = validate_https_url(str(proj.get("url") or ""), f"community_projects[{idx}].url")
            if not url:
                errors.append(f"community_projects[{idx}]: missing url")
        except ValueError as exc:
            errors.append(str(exc))
    return errors


def cache_avatar(
    sponsor_id: str,
    *,
    avatar_url: str = "",
    avatar_file: Path | None = None,
    avatar_dir: Path = DEFAULT_AVATAR_DIR,
) -> str:
    """Download or read an image and rasterize to a safe local PNG/WebP file."""
    if not avatar_url and not avatar_file:
        return ""
    avatar_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="etaf-avatar-") as tmp:
        raw_path = Path(tmp) / "source"
        if avatar_file:
            if not avatar_file.is_file():
                raise ValueError(f"Avatar file does not exist: {avatar_file}")
            if avatar_file.suffix.lower() == ".svg":
                raise ValueError("Raw SVG avatars are rejected; supply PNG, WebP or JPEG")
            shutil.copyfile(avatar_file, raw_path)
        else:
            clean_url = validate_https_url(avatar_url, "avatar_url")
            req = Request(clean_url, headers={"User-Agent": "etaf-sponsors/1.0"})
            with urlopen(req, timeout=20) as resp:
                ctype = (resp.headers.get("Content-Type") or "").lower()
                if "svg" in ctype or "html" in ctype:
                    raise ValueError(f"Rejected unsafe avatar Content-Type: {ctype}")
                blob = resp.read(5 * 1024 * 1024 + 1)
                if len(blob) > 5 * 1024 * 1024:
                    raise ValueError("Avatar exceeds 5 MB limit")
                raw_path.write_bytes(blob)

        out_webp = avatar_dir / f"{sponsor_id}.webp"
        out_png = avatar_dir / f"{sponsor_id}.png"

        # Prefer site's bundled sharp to transcode to a clean 160x160 WebP.
        sharp_dir = SITE / "node_modules" / "sharp"
        if sharp_dir.is_dir() and shutil.which("node"):
            script = (
                "import sharp from 'sharp';"
                "await sharp(process.argv[1]).resize(160, 160, { fit: 'cover' }).webp({ quality: 86 }).toFile(process.argv[2]);"
            )
            res = subprocess.run(
                ["node", "--input-type=module", "-e", script, str(raw_path), str(out_webp)],
                cwd=SITE,
                capture_output=True,
                text=True,
                timeout=30,
            )
            if res.returncode == 0 and out_webp.is_file():
                return f"{MEDIA_BASE_URL}/sponsor/avatars/{out_webp.name}"

        # Fallback on macOS: sips rasterizes safely to PNG.
        if shutil.which("sips"):
            res = subprocess.run(
                ["sips", "-s", "format", "png", "-Z", "160", str(raw_path), "--out", str(out_png)],
                capture_output=True,
                text=True,
                timeout=30,
            )
            if res.returncode == 0 and out_png.is_file():
                return f"{MEDIA_BASE_URL}/sponsor/avatars/{out_png.name}"

        raise RuntimeError("Could not transcode avatar (neither sharp nor sips succeeded)")


def upsert_sponsor(data: dict, entry: dict) -> tuple[dict, str]:
    """Merge ENTRY into DATA['sponsors'], accumulating amount for existing sponsors."""
    sponsors = data.setdefault("sponsors", [])
    tiers = data.get("tiers") or []
    entry_url = (entry.get("url") or "").strip().lower().rstrip("/")
    entry_name = (entry.get("name") or "").strip().lower()
    entry_id = (entry.get("id") or "").strip()

    existing = None
    for item in sponsors:
        if entry_id and item.get("id") == entry_id:
            existing = item
            break
        if entry_name and item.get("name", "").strip().lower() == entry_name:
            item_url = (item.get("url") or "").strip().lower().rstrip("/")
            if not entry_url or not item_url or entry_url == item_url:
                existing = item
                break

    if existing is not None:
        total = int(existing.get("amount_cny") or 0) + int(entry.get("amount_cny") or 0)
        existing["amount_cny"] = total
        existing["tier"] = resolve_tier(total, tiers)
        existing["status"] = "active"
        for key in ("kind", "url", "github", "avatar", "tagline", "quote", "built_project"):
            if entry.get(key):
                existing[key] = entry[key]
        if entry.get("using_apps"):
            merged_apps = list(dict.fromkeys([*(existing.get("using_apps") or []), *entry["using_apps"]]))[:3]
            existing["using_apps"] = merged_apps
        if existing.get("tier") == "patron" or existing.get("kind") in ("brand", "project"):
            existing["featured"] = True
        return existing, "updated"

    amount = int(entry.get("amount_cny") or 0)
    tier = entry.get("tier") or resolve_tier(amount, tiers)
    clean = {
        "id": entry_id or f"{datetime.now(timezone.utc).strftime('%Y-%m')}-{slugify(entry.get('name') or 'anon')}",
        "name": entry.get("name") or "",
        "kind": entry.get("kind") or "individual",
        "tier": tier,
        "amount_cny": amount,
        "channel": entry.get("channel") or "direct",
        "url": entry.get("url") or "",
        "github": entry.get("github") or "",
        "avatar": entry.get("avatar") or "",
        "tagline": entry.get("tagline") or "",
        "using_apps": list(entry.get("using_apps") or [])[:3],
        "quote": entry.get("quote") or "",
        "since": entry.get("since") or datetime.now(timezone.utc).strftime("%Y-%m-%d"),
        "status": entry.get("status") or "active",
        "public": bool(entry.get("public", True)),
        "featured": bool(entry.get("featured") or tier == "patron" or entry.get("kind") in ("brand", "project")),
    }
    if entry.get("built_project"):
        clean["built_project"] = entry["built_project"]
    sponsors.append(clean)
    return clean, "added"


def append_private_feedback(record: dict, log_path: Path = DEFAULT_PRIVATE_LOG) -> None:
    log_path.parent.mkdir(parents=True, exist_ok=True)
    line = json.dumps(record, ensure_ascii=False) + "\n"
    fd = os.open(str(log_path), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as fh:
        fh.write(line)


def render_github_markdown(data: dict, lang: str = "en", *, profile_mode: bool = False) -> str:
    """Render deterministic GitHub README sponsor section from sponsors.json."""
    entries = [
        item for item in (data.get("sponsors") or ())
        if item.get("public", True) and item.get("status", "active") == "active"
    ]
    past = [
        item for item in (data.get("sponsors") or ())
        if item.get("public", True) and item.get("status") == "past"
    ]
    entries.sort(
        key=lambda x: (-int(x.get("amount_cny") or 0), str(x.get("since") or ""), str(x.get("name") or ""))
    )
    featured = [
        x for x in entries
        if x.get("featured") or x.get("tier") == "patron" or x.get("kind") in ("brand", "project")
    ]
    featured_ids = {x.get("id") for x in featured}
    supporters = [x for x in entries if x.get("id") not in featured_ids]

    if lang == "zh":
        intro = (
            "ETAF 与本仓库内的全部包均按 GPL-3.0-or-later 免费开源。"
            "如果 ETAF 对你有帮助，欢迎前往 [etaf.top/zh-cn/sponsor](https://etaf.top/zh-cn/sponsor/) 赞助支持；"
            "完整致谢名单见 [etaf.top/zh-cn/sponsors](https://etaf.top/zh-cn/sponsors/)。"
        )
    else:
        intro = (
            "ETAF and every package in this monorepo are free software under GPL-3.0-or-later. "
            "If you find ETAF useful, consider [supporting its development](https://etaf.top/sponsor/) "
            "— and see everyone backing the project on [etaf.top/sponsors](https://etaf.top/sponsors/)."
        )

    lines: list[str] = [intro]
    if not featured and not supporters and not past:
        return "\n".join(lines)

    def fmt_link(name: str, url: str) -> str:
        return f"[{name}]({url})" if url else name

    if featured:
        lines.append("")
        lines.append("### 生态与品牌赞助人" if lang == "zh" else "### Patrons, Brands & Projects")
        lines.append("")
        for s in featured:
            primary_url = s.get("url") or s.get("github") or ""
            label = f"**{fmt_link(s['name'], primary_url)}**"
            extras: list[str] = []
            if s.get("tagline"):
                extras.append(s["tagline"])
            if s.get("github") and s["github"] != primary_url:
                extras.append(f"[GitHub]({s['github']})")
            built = s.get("built_project") or {}
            if built.get("name") and built.get("url"):
                built_prefix = "自研作品" if lang == "zh" else "Built"
                extras.append(f"{built_prefix}: [{built['name']}]({built['url']})")
            suffix = (" — " if lang == "en" else "：") + " · ".join(extras) if extras else ""
            lines.append(f"- {label}{suffix}")

    if supporters:
        lines.append("")
        lines.append("### 支持者" if lang == "zh" else "### Supporters")
        lines.append("")
        chips = [fmt_link(s["name"], s.get("url") or s.get("github") or "") for s in supporters]
        lines.append(" · ".join(chips))

    if past and not profile_mode:
        lines.append("")
        prefix = "**历史荣誉鸣谢**：" if lang == "zh" else "**Past sponsors**: "
        chips = [fmt_link(s["name"], s.get("url") or s.get("github") or "") for s in past]
        lines.append(prefix + " · ".join(chips))

    return "\n".join(lines)


def resolve_admin_token(explicit_token: str = "") -> str:
    if explicit_token and explicit_token.strip():
        return explicit_token.strip()
    env_tok = os.environ.get("ETAF_SPONSOR_ADMIN_TOKEN") or os.environ.get("SPONSOR_ADMIN_TOKEN") or ""
    if env_tok.strip():
        return env_tok.strip()
    if DEFAULT_TOKEN_FILE.is_file():
        return DEFAULT_TOKEN_FILE.read_text(encoding="utf-8").strip()
    return ""


def api_request(method: str, path: str, *, api_base: str, token: str, payload: dict | None = None) -> dict:
    resolved = resolve_admin_token(token)
    if not resolved:
        raise ValueError("Set ETAF_SPONSOR_ADMIN_TOKEN or ~/.pi/agent/local/skills/etaf-sponsor/admin-token")
    url = api_base.rstrip("/") + path
    body = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {
        "Authorization": f"Bearer {resolved}",
        "User-Agent": "etaf-sponsors-cli/1.0",
    }
    if body is not None:
        headers["Content-Type"] = "application/json"
    req = Request(url, data=body, headers=headers, method=method)
    with urlopen(req, timeout=20) as resp:
        return json.loads(resp.read().decode("utf-8"))


def run_sync_docs(repo_root: Path = REPO_ROOT) -> None:
    sync_script = repo_root / "scripts" / "sync-generated-docs.py"
    if sync_script.is_file():
        subprocess.run([sys.executable, str(sync_script), "--write"], check=True)


def cmd_validate(args: argparse.Namespace) -> int:
    data = load_registry(args.data)
    errs = validate_registry(data, public_dir=args.data.parents[2] / "public")
    if errs:
        for err in errs:
            print(err, file=sys.stderr)
        return 1
    print(f"sponsors.json OK ({len(data.get('sponsors') or ())} sponsor(s))")
    return 0


def cmd_add(args: argparse.Namespace) -> int:
    data = load_registry(args.data)
    url = validate_https_url(args.url or "", "url")
    github = validate_https_url(args.github or "", "github")
    built = None
    if args.built_name or args.built_url:
        built_url = validate_https_url(args.built_url or "", "built_url")
        built = {
            "name": (args.built_name or "").strip(),
            "url": built_url,
            "summary": (args.built_summary or "").strip(),
        }
    sponsor_id = args.id or f"{datetime.now(timezone.utc).strftime('%Y-%m')}-{slugify(args.name or 'anon')}"
    avatar_rel = cache_avatar(
        sponsor_id,
        avatar_url=args.avatar_url or "",
        avatar_file=Path(args.avatar_file) if args.avatar_file else None,
        avatar_dir=args.avatar_dir,
    )
    using_apps = [a.strip() for a in (args.using_apps or "").split(",") if a.strip()][:3]
    entry = {
        "id": sponsor_id,
        "name": "" if args.anonymous else (args.name or "").strip(),
        "kind": args.kind,
        "amount_cny": args.amount,
        "channel": args.channel,
        "url": "" if args.anonymous else url,
        "github": "" if args.anonymous else github,
        "avatar": "" if args.anonymous else avatar_rel,
        "tagline": "" if args.anonymous else (args.tagline or "").strip(),
        "using_apps": [] if args.anonymous else using_apps,
        "quote": "" if args.anonymous else (args.quote or "").strip(),
        "built_project": None if args.anonymous else built,
        "public": not args.anonymous,
        "since": args.since or datetime.now(timezone.utc).strftime("%Y-%m-%d"),
    }
    saved, action = upsert_sponsor(data, entry)
    errs = validate_registry(data, public_dir=args.avatar_dir.parents[1] if args.avatar_dir else None)
    if errs:
        raise ValueError("; ".join(errs))
    save_registry(data, args.data)
    if args.sync_docs:
        run_sync_docs()
    print(f"{action} sponsor id={saved['id']} name={saved['name'] or '(anonymous)'} tier={saved['tier']} amount=¥{saved['amount_cny']}")
    return 0


def cmd_pull(args: argparse.Namespace) -> int:
    res = api_request("POST", "/admin/pending", api_base=args.api_base, token=args.token, payload={"limit": args.limit})
    items = res.get("items") or []
    if args.json:
        print(json.dumps(items, ensure_ascii=False, indent=2))
        return 0
    if not items:
        print("No pending sponsor submissions.")
        return 0
    for item in items:
        who = item["name"] if item.get("is_public") else "(anonymous)"
        print(f"{item['code']}  [{item['status']}]  ¥{item['amount_cny']} ({item['channel']})  {who} ({item['kind']})")
        if item.get("url"):
            print(f"  url: {item['url']}")
        if item.get("github"):
            print(f"  github: {item['github']}")
        if item.get("tagline"):
            print(f"  tagline: {item['tagline']}")
        if item.get("email"):
            print(f"  email (private): {item['email']}")
        survey = item.get("survey")
        if survey:
            if survey.get("using_apps"):
                print(f"  uses: {', '.join(survey['using_apps'])}")
            if survey.get("has_built"):
                print(f"  built: {survey.get('built_name')} {survey.get('built_url')} (showcase={survey.get('allow_showcase')})")
            if survey.get("message"):
                vis = "public" if survey.get("message_public") else "private"
                print(f"  message ({vis}): {survey['message']}")
    return 0


def cmd_approve(args: argparse.Namespace) -> int:
    res = api_request("POST", "/admin/pending", api_base=args.api_base, token=args.token, payload={"limit": 200})
    target = args.code.strip()
    match = next(
        (x for x in (res.get("items") or []) if x["id"] == target or x["code"].upper() == target.upper()),
        None,
    )
    if not match:
        raise ValueError(f"Pending submission not found: {target}")

    data = load_registry(args.data)
    survey = match.get("survey") or {}
    is_public = bool(match.get("is_public"))
    sponsor_id = f"{datetime.now(timezone.utc).strftime('%Y-%m')}-{slugify(match.get('name') or match['code'])}"
    avatar_rel = ""
    if is_public and match.get("avatar_url"):
        avatar_rel = cache_avatar(sponsor_id, avatar_url=match["avatar_url"], avatar_dir=args.avatar_dir)

    built_project = None
    if is_public and survey.get("has_built") and survey.get("allow_showcase") and survey.get("built_name") and survey.get("built_url"):
        built_project = {
            "name": survey["built_name"],
            "url": validate_https_url(survey["built_url"], "built_url"),
            "summary": survey.get("built_summary") or "",
        }

    public_quote = survey.get("message", "") if (is_public and survey.get("message_public")) else ""
    entry = {
        "id": sponsor_id,
        "name": match.get("name", "") if is_public else "",
        "kind": match.get("kind", "individual"),
        "amount_cny": match.get("amount_cny", 0),
        "channel": match.get("channel", "direct"),
        "url": match.get("url", "") if is_public else "",
        "github": match.get("github", "") if is_public else "",
        "avatar": avatar_rel,
        "tagline": match.get("tagline", "") if is_public else "",
        "using_apps": (survey.get("using_apps") or [])[:3] if is_public else [],
        "quote": public_quote,
        "built_project": built_project,
        "public": is_public,
        "since": datetime.now(timezone.utc).strftime("%Y-%m-%d"),
    }

    if is_public:
        saved, action = upsert_sponsor(data, entry)
        save_registry(data, args.data)
    else:
        saved, action = entry, "recorded-private-only"

    # Persist private details (email + non-public feedback) strictly outside git.
    append_private_feedback(
        {
            "approved_at": datetime.now(timezone.utc).isoformat(),
            "code": match["code"],
            "id": match["id"],
            "amount_cny": match["amount_cny"],
            "channel": match["channel"],
            "is_public": is_public,
            "name": match.get("name", ""),
            "email": match.get("email", ""),
            "survey": survey,
        },
        log_path=args.private_log,
    )

    api_request(
        "POST",
        "/admin/review",
        api_base=args.api_base,
        token=args.token,
        payload={"id": match["id"], "status": "approved", "note": args.note or ""},
    )

    if args.sync_docs:
        run_sync_docs()
    print(f"Approved {match['code']} ({action}); private log updated at {args.private_log}")
    return 0


def cmd_reject(args: argparse.Namespace) -> int:
    res = api_request(
        "POST",
        "/admin/review",
        api_base=args.api_base,
        token=args.token,
        payload={"code": args.code, "status": "rejected", "note": args.note or ""},
    )
    print(f"Rejected {res.get('code')} (id={res.get('id')})")
    return 0


def cmd_invite(args: argparse.Namespace) -> int:
    res = api_request(
        "POST",
        "/admin/invite",
        api_base=args.api_base,
        token=args.token,
        payload={
            "amount_cny": args.amount,
            "cadence": args.cadence,
            "kind": args.kind,
            "preset_name": args.name or "",
            "note": args.note or "",
        },
    )
    print(f"Invite code: {res['code']} (¥{res['amount_cny']})")
    print(f"  ZH: {res['invite_url_zh']}")
    print(f"  EN: {res['invite_url_en']}")
    return 0


def cmd_sync(args: argparse.Namespace) -> int:
    res = api_request("POST", "/admin/overview", api_base=args.api_base, token=args.token, payload={})
    approved = res.get("approved") or []
    data = load_registry(args.data)
    changed = 0
    origin = f"{urlparse(args.api_base).scheme}://{urlparse(args.api_base).netloc}"
    for item in approved:
        if not item.get("is_public") or not (item.get("name") or "").strip():
            continue
        sid = f"edge-{item['id'][:12]}"
        raw_av = str(item.get("avatar_url") or "").strip()
        avatar_rel = ""
        if raw_av.startswith("/api/sponsor/avatar/"):
            avatar_rel = cache_avatar(sid, avatar_url=origin + raw_av, avatar_dir=args.avatar_dir)
        elif raw_av.startswith("https://"):
            avatar_rel = cache_avatar(sid, avatar_url=raw_av, avatar_dir=args.avatar_dir)
        entry = {
            "id": sid,
            "name": item["name"],
            "kind": item.get("kind") or "individual",
            "tier": item.get("tier") or resolve_tier(int(item.get("amount_cny") or 0)),
            "cadence": item.get("cadence") or "once",
            "amount_cny": int(item.get("amount_cny") or 0),
            "channel": item.get("channel") or "direct",
            "url": item.get("url") or "",
            "github": item.get("github") or "",
            "avatar": avatar_rel,
            "tagline": item.get("tagline") or "",
            "using_apps": list(item.get("using_apps") or [])[:3],
            "quote": item.get("quote") or "",
            "built_project": item.get("built_project"),
            "status": "past" if item.get("status") == "past" else "active",
            "public": True,
            "since": datetime.fromtimestamp(int(item.get("created_at") or 0), tz=timezone.utc).strftime("%Y-%m-%d")
            if item.get("created_at")
            else datetime.now(timezone.utc).strftime("%Y-%m-%d"),
        }
        # Replace idempotently rather than double-adding amount on repeated sync runs
        existing_idx = next((i for i, s in enumerate(data.get("sponsors") or []) if s.get("id") == sid), None)
        if existing_idx is not None:
            data["sponsors"][existing_idx] = {**data["sponsors"][existing_idx], **entry}
        else:
            upsert_sponsor(data, entry)
        changed += 1

    errs = validate_registry(data)
    if errs:
        raise ValueError("; ".join(errs))
    save_registry(data, args.data)
    if args.sync_docs:
        run_sync_docs()
    print(f"Synced {changed} public sponsor(s) into {args.data}")
    return 0


def cmd_render_github(args: argparse.Namespace) -> int:
    data = load_registry(args.data)
    md = render_github_markdown(data, lang=args.lang, profile_mode=args.profile)
    if args.out:
        Path(args.out).write_text(md + "\n", encoding="utf-8")
        print(f"Wrote {args.out}")
    else:
        print(md)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=DEFAULT_DATA_FILE)
    parser.add_argument("--avatar-dir", type=Path, default=DEFAULT_AVATAR_DIR)
    parser.add_argument("--private-log", type=Path, default=DEFAULT_PRIVATE_LOG)
    parser.add_argument("--api-base", default=os.environ.get("ETAF_SPONSOR_API_BASE", DEFAULT_API_BASE))
    parser.add_argument("--token", default=os.environ.get("ETAF_SPONSOR_ADMIN_TOKEN", ""))

    sub = parser.add_subparsers(dest="cmd", required=True)

    p_val = sub.add_parser("validate", help="Validate sponsors.json schema and assets")
    p_val.set_defaults(func=cmd_validate)

    p_add = sub.add_parser("add", help="Add or merge a direct/private/Afdian sponsor into sponsors.json")
    p_add.add_argument("--id", default="")
    p_add.add_argument("--name", default="")
    p_add.add_argument("--amount", type=int, required=True)
    p_add.add_argument("--kind", choices=ALLOWED_KINDS, default="individual")
    p_add.add_argument("--channel", choices=ALLOWED_CHANNELS, default="direct")
    p_add.add_argument("--url", default="")
    p_add.add_argument("--github", default="")
    p_add.add_argument("--avatar-url", default="")
    p_add.add_argument("--avatar-file", default="")
    p_add.add_argument("--tagline", default="")
    p_add.add_argument("--using-apps", default="")
    p_add.add_argument("--quote", default="")
    p_add.add_argument("--built-name", default="")
    p_add.add_argument("--built-url", default="")
    p_add.add_argument("--built-summary", default="")
    p_add.add_argument("--since", default="")
    p_add.add_argument("--anonymous", action="store_true")
    p_add.add_argument("--sync-docs", action="store_true")
    p_add.set_defaults(func=cmd_add)

    p_pull = sub.add_parser("pull", help="List pending submissions from Worker admin API")
    p_pull.add_argument("--limit", type=int, default=50)
    p_pull.add_argument("--json", action="store_true")
    p_pull.set_defaults(func=cmd_pull)

    p_app = sub.add_parser("approve", help="Approve a pending code, merge into sponsors.json, and archive private notes")
    p_app.add_argument("code")
    p_app.add_argument("--note", default="")
    p_app.add_argument("--sync-docs", action="store_true")
    p_app.set_defaults(func=cmd_approve)

    p_rej = sub.add_parser("reject", help="Reject a pending code in Worker")
    p_rej.add_argument("code")
    p_rej.add_argument("--note", default="")
    p_rej.set_defaults(func=cmd_reject)

    p_gh = sub.add_parser("render-github", help="Render GitHub README or org profile sponsor markdown")
    p_gh.add_argument("--lang", choices=("en", "zh"), default="en")
    p_gh.add_argument("--profile", action="store_true")
    p_gh.add_argument("--out", default="")
    p_gh.set_defaults(func=cmd_render_github)

    p_inv = sub.add_parser("invite", help="Create a pre-paid invite link for a private offline sponsor")
    p_inv.add_argument("--amount", type=int, required=True)
    p_inv.add_argument("--cadence", choices=ALLOWED_CADENCES, default="once")
    p_inv.add_argument("--kind", choices=ALLOWED_KINDS, default="brand")
    p_inv.add_argument("--name", default="")
    p_inv.add_argument("--note", default="")
    p_inv.set_defaults(func=cmd_invite)

    p_sync = sub.add_parser("sync", help="Sync all approved Worker sponsors into sponsors.json and READMEs")
    p_sync.add_argument("--sync-docs", action="store_true")
    p_sync.set_defaults(func=cmd_sync)

    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print(f"error: {exc}", file=sys.stderr)
        raise SystemExit(1)
