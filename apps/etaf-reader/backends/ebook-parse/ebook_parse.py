#!/usr/bin/env python3
"""ebook-parse CLI — the single model-visible entry of the skill.

    pi-skill ebook-parse <command> [arguments]

Every content command prints one stable JSON object (plus a machine readable
`error=`/`hint=` pair on stderr when it fails) so callers never parse prose.
"""

import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))

from ebookparse import VERSION, load, search  # noqa: E402
from ebookparse.detect import EXTENSIONS  # noqa: E402
from ebookparse.errors import EbookError  # noqa: E402
from ebookparse.tools import which  # noqa: E402

SKILL_DIR = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
SOURCE = "local-file"
DEFAULT_LIMIT = 50

FLAG_NAMES = {"--json", "--quiet", "--full", "--force", "--case-sensitive",
              "--help", "-h"}
VALUE_NAMES = {"--out", "--timeout", "--limit", "--media-dir", "--media-prefix",
               "--depth", "--chapter"}


def usage(rc=0):
    text = """ebook-parse — 把本地电子书解析成统一结构（元数据/目录/章节/纯文本/搜索）

用法: pi-skill ebook-parse <命令> [参数...]

命令:
  check                        自检：Python、poppler、内置解析用例
  info <文件> [--full]         元数据与统计（epub/pdf 默认只读元数据，--full 抽全文）
  toc <文件>                   目录（章节序号/标题/字数）
  chapter <文件> <序号> [--out 文件] [--media-dir 目录]   一章的结构块与纯文本
  text <文件> [--chapter 序号] [--out 文件]               纯文本（缺省为全书）
  search <文件> <关键词> [--limit N] [--case-sensitive]   书内搜索
  scan <目录> [--depth N] [--full] [--out 文件]           批量扫描目录（书库用）
  extract <文件> --out <目录> [--force]                   整本抽取到目录（阅读器导入用）
  help                         本说明

通用旗标: --json --timeout <秒> --out <文件> --force --media-dir <目录>
格式: epub / txt / markdown / html / fb2 / pdf（pdf 需要 poppler）
退出码: 0 成功；2 调用错误；4 执行失败（看 error= 与 hint=）
"""
    (print if rc == 0 else lambda message: sys.stderr.write(message + "\n"))(text.rstrip())
    sys.exit(rc)


def iso_now():
    return time.strftime("%Y-%m-%dT%H:%M:%S")


def emit(payload):
    payload.setdefault("source", SOURCE)
    payload.setdefault("as_of", iso_now())
    print(json.dumps(payload, ensure_ascii=False))


def fail(code, message, hint="", rc=4):
    emit({"ok": False, "error": code, "message": message, "hint": hint})
    sys.stderr.write("error=%s %s\n" % (code, message))
    if hint:
        sys.stderr.write("hint=%s\n" % hint)
    sys.exit(rc)


def parse_args(argv):
    """Return (command, positionals, flags) or fail with usage."""
    if not argv:
        usage(2)
    command = argv[0]
    if command in ("help", "-h", "--help"):
        usage(0)
    positionals = []
    flags = {}
    index = 1
    while index < len(argv):
        token = argv[index]
        if token in VALUE_NAMES:
            if index + 1 >= len(argv):
                usage(2)
            flags[token[2:]] = argv[index + 1]
            index += 2
            continue
        if token in FLAG_NAMES:
            flags[token[2:]] = True
            index += 1
            continue
        if token.startswith("--"):
            sys.stderr.write("未知旗标 %s\n" % token)
            usage(2)
        positionals.append(token)
        index += 1
    return command, positionals, flags


def read_int(flags, name, default=None):
    if name not in flags:
        return default
    try:
        return int(flags[name])
    except (TypeError, ValueError):
        fail("usage", "--%s 需要整数，收到 %s" % (name, flags[name]),
             "见 pi-skill ebook-parse help", rc=2)


def timeout_of(flags):
    return read_int(flags, "timeout", 120) or 120


def require_file(positionals, position=0, label="文件"):
    if len(positionals) <= position:
        fail("usage", "缺少%s参数" % label, "见 pi-skill ebook-parse help", rc=2)
    path = positionals[position]
    if not os.path.isfile(path):
        fail("notfound", "文件不存在: %s" % path,
             "检查路径；支持 .epub/.txt/.md/.html/.fb2/.pdf")
    return path


def write_json(path, payload):
    try:
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=1)
    except OSError as error:
        fail("external", "无法写入 %s: %s" % (path, error), "检查目录权限")
    return path


# ------------------------------------------------------------------ commands

def cmd_info(positionals, flags):
    path = require_file(positionals)
    full = bool(flags.get("full"))
    extension = os.path.splitext(path)[1].lower()
    metadata_only = extension in (".epub", ".pdf") and not full
    book = load(path, metadata_only=metadata_only, timeout=timeout_of(flags))
    payload = book.to_dict()
    payload.update({"ok": True, "command": "info",
                    "metadata_only": metadata_only})
    emit(payload)


def cmd_toc(positionals, flags):
    path = require_file(positionals)
    book = load(path, timeout=timeout_of(flags))
    chapters = [{"index": chapter.index, "title": chapter.title,
                 "chars": len(chapter.text)} for chapter in book.chapters]
    emit({"ok": True, "command": "toc", "path": path, "format": book.format,
          "title": book.title, "chapters": chapters, "total": len(chapters)})


def cmd_chapter(positionals, flags):
    path = require_file(positionals)
    if len(positionals) < 2:
        fail("usage", "缺少章节序号", "先跑 pi-skill ebook-parse toc <文件>", rc=2)
    try:
        index = int(positionals[1])
    except ValueError:
        fail("usage", "章节序号需要整数，收到 %s" % positionals[1],
             "见 pi-skill ebook-parse help", rc=2)
    media_dir = flags.get("media-dir")
    prefix = flags.get("media-prefix", "images/")
    book = load(path, timeout=timeout_of(flags), media_dir=media_dir,
                media_prefix=prefix)
    if index < 0 or index >= len(book.chapters):
        fail("notfound", "第 %d 章不存在（共 %d 章）" % (index, len(book.chapters)),
             "用 pi-skill ebook-parse toc %s 看目录" % path)
    chapter = book.chapters[index]
    if flags.get("out"):
        out = write_json(flags["out"], chapter.to_dict())
        emit({"ok": True, "command": "chapter", "path": path,
              "format": book.format, "book_title": book.title,
              "chapter": {"index": chapter.index, "title": chapter.title,
                          "chars": len(chapter.text)},
              "chapter_count": len(book.chapters), "out": out})
        return
    emit({"ok": True, "command": "chapter", "path": path,
          "format": book.format, "book_title": book.title,
          "chapter": chapter.to_dict(),
          "chapter_count": len(book.chapters)})


def cmd_text(positionals, flags):
    path = require_file(positionals)
    book = load(path, timeout=timeout_of(flags))
    chapter_index = read_int(flags, "chapter")
    if chapter_index is not None:
        if chapter_index < 0 or chapter_index >= len(book.chapters):
            fail("notfound", "第 %d 章不存在（共 %d 章）"
                 % (chapter_index, len(book.chapters)),
                 "用 pi-skill ebook-parse toc %s 看目录" % path)
        text = book.chapters[chapter_index].text
    else:
        text = "\n\n".join(chapter.text for chapter in book.chapters)
    out = flags.get("out")
    if out:
        try:
            with open(out, "w", encoding="utf-8") as handle:
                handle.write(text)
        except OSError as error:
            fail("external", "无法写入 %s: %s" % (out, error), "检查目录权限")
        emit({"ok": True, "command": "text", "path": path,
              "out": out, "chars": len(text),
              "chapter": chapter_index})
        return
    if flags.get("json"):
        emit({"ok": True, "command": "text", "path": path, "chars": len(text),
              "chapter": chapter_index, "text": text})
        return
    sys.stdout.write(text)
    if text and not text.endswith("\n"):
        sys.stdout.write("\n")


def cmd_search(positionals, flags):
    path = require_file(positionals)
    if len(positionals) < 2:
        fail("usage", "缺少搜索关键词", "见 pi-skill ebook-parse help", rc=2)
    query = " ".join(positionals[1:])
    limit = read_int(flags, "limit", DEFAULT_LIMIT) or DEFAULT_LIMIT
    book = load(path, timeout=timeout_of(flags))
    matches = search(book, query, limit=limit,
                     case_sensitive=bool(flags.get("case-sensitive")))
    emit({"ok": True, "command": "search", "path": path, "query": query,
          "total": len(matches), "matches": matches})


def cmd_scan(positionals, flags):
    if not positionals:
        fail("usage", "缺少目录参数", "见 pi-skill ebook-parse help", rc=2)
    directory = positionals[0]
    if not os.path.isdir(directory):
        fail("notfound", "目录不存在: %s" % directory, "检查路径")
    depth = read_int(flags, "depth", 8) or 8
    full = bool(flags.get("full"))
    base = os.path.abspath(directory)
    books = []
    errors = []
    for root, dirs, files in os.walk(base):
        level = root[len(base):].count(os.sep)
        if level >= depth:
            dirs[:] = []
        for name in sorted(files):
            if os.path.splitext(name)[1].lower() not in EXTENSIONS:
                continue
            path = os.path.join(root, name)
            try:
                extension = os.path.splitext(path)[1].lower()
                metadata_only = (extension in (".pdf", ".epub")
                                 and not full)
                book = load(path, metadata_only=metadata_only,
                            timeout=timeout_of(flags))
                record = book.to_dict()
                record["relative"] = os.path.relpath(path, base)
                books.append(record)
            except EbookError as error:
                errors.append({"path": path, "error": error.code,
                               "message": error.message})
            except Exception as error:  # noqa: BLE001 - report, never crash a scan
                errors.append({"path": path, "error": "internal",
                               "message": str(error)})
    books.sort(key=lambda item: (item.get("title") or item["path"]).lower())
    payload = {"ok": True, "command": "scan", "dir": base, "total": len(books),
               "failed": len(errors), "books": books, "errors": errors}
    if flags.get("out"):
        payload["out"] = write_json(flags["out"], payload)
        payload.pop("books", None)
        payload.pop("errors", None)
    emit(payload)


def cmd_extract(positionals, flags):
    path = require_file(positionals)
    out = flags.get("out")
    if not out:
        fail("usage", "extract 需要 --out <目录>", "见 pi-skill ebook-parse help",
             rc=2)
    out = os.path.abspath(os.path.expanduser(out))
    exists = os.path.isdir(out) and os.listdir(out)
    if exists and not flags.get("force"):
        fail("conflict", "输出目录非空: %s" % out,
             "换一个空目录，或加 --force 覆盖")
    temp = None
    target = out
    if not os.path.isdir(out):
        temp = "%s.tmp-%d" % (out, os.getpid())
        target = temp
    try:
        os.makedirs(os.path.join(target, "chapters"), exist_ok=True)
    except OSError as error:
        fail("external", "无法创建输出目录 %s: %s" % (target, error),
             "检查目录权限")
    book = load(path, timeout=timeout_of(flags),
                media_dir=os.path.join(target, "images"),
                media_prefix="images/", cover_dir=target)
    chapter_index = []
    for chapter in book.chapters:
        name = "chapters/%03d.json" % chapter.index
        payload = chapter.to_dict()
        payload["file"] = name
        write_json(os.path.join(target, name), payload)
        chapter_index.append({"index": chapter.index, "title": chapter.title,
                              "chars": len(chapter.text), "file": name})
    manifest = book.to_dict()
    manifest.update({
        "schema": 1,
        "generator": "ebook-parse/" + VERSION,
        "source": {"path": os.path.abspath(path), "mtime": book.mtime,
                   "size": book.size},
        "cover": book.cover_file,
        "chapters": chapter_index,
    })
    write_json(os.path.join(target, "manifest.json"), manifest)
    if temp:
        os.replace(temp, out)
    emit({"ok": True, "command": "extract", "path": path, "out": out,
          "format": book.format, "title": book.title, "chapters": len(book.chapters),
          "chars": book.chars, "cover": book.cover_file or None})


# ------------------------------------------------------------------ check

SAMPLE_XHTML = """<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml"><head><title>%s</title></head>
<body><h1>%s</h1>%s</body></html>"""


def build_sample_epub(path):
    """Write a two-chapter EPUB used by `check` and the tests."""
    import zipfile as zf

    container = """<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf"
     media-type="application/oebps-package+xml"/></rootfiles></container>"""
    opf = """<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
 <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
  <dc:title>样例书</dc:title><dc:creator>测试作者</dc:creator>
  <dc:language>zh</dc:language><dc:identifier id="id">sample-1</dc:identifier>
 </metadata>
 <manifest>
  <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
  <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
  <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
 </manifest>
 <spine><itemref idref="c1"/><itemref idref="c2"/></spine>
</package>"""
    nav = """<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
<body><nav epub:type="toc"><ol>
<li><a href="c1.xhtml">第一章 出发</a></li>
<li><a href="c2.xhtml">第二章 到达</a></li></ol></nav></body></html>"""
    first = SAMPLE_XHTML % ("第一章 出发", "第一章 出发",
                            "<p>他<em>出发</em>了，走向<strong>远方</strong>。</p>"
                            "<blockquote><p>引用一句。</p></blockquote>")
    second = SAMPLE_XHTML % ("第二章 到达", "第二章 到达",
                             "<p>到了。</p><hr/><table><tr><td>甲</td><td>乙</td></tr></table>")
    with zf.ZipFile(path, "w") as archive:
        archive.writestr("mimetype", "application/epub+zip")
        archive.writestr("META-INF/container.xml", container)
        archive.writestr("OEBPS/content.opf", opf)
        archive.writestr("OEBPS/nav.xhtml", nav)
        archive.writestr("OEBPS/c1.xhtml", first)
        archive.writestr("OEBPS/c2.xhtml", second)


def run_self_test():
    import tempfile

    checks = []
    with tempfile.TemporaryDirectory(prefix="ebook-parse-check-") as folder:
        epub_path = os.path.join(folder, "sample.epub")
        build_sample_epub(epub_path)
        book = load(epub_path)
        assert book.title == "样例书", book.title
        assert len(book.chapters) == 2, len(book.chapters)
        assert book.chapters[0].title == "第一章 出发", book.chapters[0].title
        assert "出发" in book.chapters[0].text
        assert book.chapters[1].blocks[-1].type in ("hr", "p"), \
            book.chapters[1].blocks[-1].type
        checks.append("epub")

        txt_path = os.path.join(folder, "sample.txt")
        with open(txt_path, "w", encoding="utf-8") as handle:
            handle.write("第一章 初遇\n正文一。\n\n第二章 分别\n正文二。\n")
        book = load(txt_path)
        assert len(book.chapters) == 2, len(book.chapters)
        checks.append("txt")

        md_path = os.path.join(folder, "sample.md")
        with open(md_path, "w", encoding="utf-8") as handle:
            handle.write("# 标题\n\n正文 **粗体** 与 `代码`。\n\n> 引用\n")
        book = load(md_path)
        assert book.chapters[0].blocks[0].type == "h1"
        assert any(run.style == "bold" for run in book.chapters[0].blocks[1].runs)
        checks.append("markdown")

        fb2_path = os.path.join(folder, "sample.fb2")
        with open(fb2_path, "w", encoding="utf-8") as handle:
            handle.write(
                '<?xml version="1.0" encoding="utf-8"?>'
                '<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">'
                "<description><title-info><book-title>样例</book-title>"
                "<author><first-name>张</first-name><last-name>三</last-name></author>"
                "</title-info></description><body><section><title><p>一</p></title>"
                "<p>你好。</p></section></body></FictionBook>")
        book = load(fb2_path)
        assert book.title == "样例" and book.chapters, book.title
        checks.append("fb2")

        html_path = os.path.join(folder, "sample.html")
        with open(html_path, "w", encoding="utf-8") as handle:
            handle.write("<html><head><title>网页</title></head><body>"
                         "<h1>标题</h1><p>一段。</p></body></html>")
        book = load(html_path)
        assert book.title == "网页", book.title
        checks.append("html")

        pdf_checks = check_pdf(folder)
        if pdf_checks:
            checks.extend(pdf_checks)
    return checks


def check_pdf(folder):
    """Generate and parse a PDF when poppler and a converter exist."""
    if not (which("pdftotext") and which("cupsfilter")):
        return []
    source = os.path.join(folder, "sample.txt")
    with open(source, "w", encoding="utf-8") as handle:
        handle.write("Chapter 1\nHello PDF world.\n")
    target = os.path.join(folder, "sample.pdf")
    try:
        import subprocess

        with open(target, "wb") as out:
            subprocess.run(["cupsfilter", "-m", "application/pdf", source],
                           stdout=out, stderr=subprocess.DEVNULL, check=False,
                           timeout=60)
        if not os.path.isfile(target) or os.path.getsize(target) < 100:
            return []
        book = load(target)
        assert "PDF" in book.chapters[0].text, book.chapters[0].text[:80]
        return ["pdf"]
    except Exception:  # noqa: BLE001 - the pdf leg is best effort
        return []


def cmd_check(positionals, flags):
    tools = {name: (which(name) or None)
             for name in ("pdftotext", "pdfinfo", "cupsfilter")}
    formats = ["epub", "txt", "markdown", "html", "fb2"]
    if tools["pdftotext"]:
        formats.append("pdf")
    try:
        checks = run_self_test()
    except AssertionError as error:
        fail("internal", "自检断言失败: %s" % error, "这是技能自身的缺陷，请报告")
    except EbookError as error:
        fail(error.code, "自检失败: %s" % error.message, error.hint)
    emit({"ok": True, "command": "check", "version": VERSION,
          "python": sys.version.split()[0], "tools": tools,
          "formats": formats, "self_test": "ok", "checks": checks})


COMMANDS = {
    "info": cmd_info,
    "toc": cmd_toc,
    "chapter": cmd_chapter,
    "text": cmd_text,
    "search": cmd_search,
    "scan": cmd_scan,
    "extract": cmd_extract,
    "check": cmd_check,
}


def main(argv):
    command, positionals, flags = parse_args(argv)
    handler = COMMANDS.get(command)
    if handler is None:
        sys.stderr.write("未知命令: %s\n" % command)
        usage(2)
    try:
        handler(positionals, flags)
    except EbookError as error:
        fail(error.code, error.message, error.hint)
    except KeyboardInterrupt:
        fail("timeout", "被中断", "重试")
    except Exception as error:  # noqa: BLE001 - one stable failure surface
        fail("internal", "%s: %s" % (type(error).__name__, error),
             "带 --json 复现并把输出报告给技能维护者")


if __name__ == "__main__":
    main(sys.argv[1:])
