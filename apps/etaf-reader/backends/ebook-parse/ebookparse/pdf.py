"""PDF extraction through poppler's pdftotext/pdfinfo.

PDF has no reflowable book structure: pages are fixed.  This extractor pulls
the text layer, drops repeated running heads and page numbers, joins wrapped
lines back into paragraphs, then groups them into chapters by detected
headings or by fixed page ranges.  A scanned PDF without a text layer yields
no text and reports a clear failure.
"""

import os
import re

from .errors import EbookError
from .model import Block, Book, Chapter, finalize
from .plaintext import looks_like_heading
from .tools import DEFAULT_TIMEOUT, run, which

CJK = re.compile(r"[\u3400-\u9fff\uf900-\ufaff\u3040-\u30ff\uac00-\ud7af]")
PAGE_NUMBER = re.compile(r"^\s*(?:[-–—]?\s*\d{1,4}\s*[-–—]?|[ivxlcdm]{1,6}\s*)$",
                         re.IGNORECASE)
PAGES_PER_CHAPTER = 20


def _pdfinfo(path, timeout):
    """Return (pages, title, author) using pdfinfo when it is available."""
    if not which("pdfinfo"):
        return 0, "", ""
    stdout, _ = run(["pdfinfo", "-enc", "UTF-8", path], timeout=timeout)
    text = stdout.decode("utf-8", "replace")
    pages, title, author = 0, "", ""
    for line in text.splitlines():
        key, _, value = line.partition(":")
        key = key.strip().lower()
        value = value.strip()
        if key == "pages":
            try:
                pages = int(value)
            except ValueError:
                pages = 0
        elif key == "title":
            title = value
        elif key == "author":
            author = value
    return pages, title, author


def _join_lines(lines):
    """Join wrapped lines into one paragraph."""
    output = ""
    for line in lines:
        line = line.strip()
        if not line:
            continue
        if not output:
            output = line
            continue
        if output.endswith("-") and line[:1].islower():
            output = output[:-1] + line
        elif CJK.search(output[-1]) and CJK.search(line[0]):
            output += line
        else:
            output += " " + line
    return output


def _running_heads(pages):
    """Return the set of lines repeated across most pages."""
    if len(pages) < 6:
        return set()
    counts = {}
    for lines in pages:
        seen = set()
        for line in lines:
            key = re.sub(r"\d+", "#", " ".join(line.split())).strip()
            if key and len(key) <= 80 and key not in seen:
                seen.add(key)
                counts[key] = counts.get(key, 0) + 1
    threshold = max(3, int(len(pages) * 0.6))
    return {key for key, count in counts.items() if count >= threshold}


def _page_paragraphs(page_text, repeated):
    paragraphs = []
    current = []
    for line in page_text.split("\n"):
        stripped = line.strip()
        key = re.sub(r"\d+", "#", " ".join(stripped.split())).strip()
        if not stripped:
            if current:
                paragraphs.append(_join_lines(current))
                current = []
            continue
        if key in repeated or PAGE_NUMBER.match(stripped):
            continue
        current.append(line)
    if current:
        paragraphs.append(_join_lines(current))
    return [paragraph for paragraph in paragraphs if paragraph]


def parse(path, metadata_only=False, timeout=DEFAULT_TIMEOUT, media_dir=None,
          media_prefix="images/"):
    """Parse the PDF at PATH."""
    pages, title, author = _pdfinfo(path, timeout)
    if metadata_only:
        book = Book(path=path, format="pdf", title=title, author=author,
                    pages=pages)
        book.declared_chapters = 0
        return book
    if not which("pdftotext"):
        raise EbookError(
            "deps", "PDF 需要 poppler 的 pdftotext",
            "macOS: brew install poppler；Linux: apt install poppler-utils")
    stdout, _ = run(["pdftotext", "-enc", "UTF-8", path, "-"], timeout=timeout)
    text = stdout.decode("utf-8", "replace")
    raw_pages = text.split("\f")
    if raw_pages and not raw_pages[-1].strip():
        raw_pages.pop()
    page_lines = [page.split("\n") for page in raw_pages]
    repeated = _running_heads(page_lines)
    items = []  # (page number, paragraph)
    for number, page in enumerate(page_lines, start=1):
        for paragraph in _page_paragraphs("\n".join(page), repeated):
            items.append((number, paragraph))
    if not any(text.strip() for _, text in items):
        raise EbookError(
            "blocked", "PDF 没有文本层（可能是扫描件）",
            "先做 OCR（如 ocrmypdf）再读；本工具不识别图片文字")

    chapters = []
    marks = [position for position, (_, paragraph) in enumerate(items)
             if looks_like_heading(paragraph)]
    if len(marks) >= 2:
        if marks[0] > 0:
            preface = [paragraph for _, paragraph in items[:marks[0]]]
            if any(len(part) > 60 for part in preface):
                chapters.append(Chapter(index=0, title="卷首",
                                        blocks=_blocks(preface)))
        for position, start in enumerate(marks):
            end = marks[position + 1] if position + 1 < len(marks) else len(items)
            title_text = items[start][1].strip()
            body = [paragraph for _, paragraph in items[start + 1:end]]
            if not body and not title_text:
                continue
            chapters.append(Chapter(index=len(chapters), title=title_text[:60],
                                    blocks=_blocks(body)))
    else:
        groups = {}
        for number, paragraph in items:
            group = (number - 1) // PAGES_PER_CHAPTER
            groups.setdefault(group, []).append(paragraph)
        for group in sorted(groups):
            start = group * PAGES_PER_CHAPTER + 1
            end = start + PAGES_PER_CHAPTER - 1
            chapters.append(Chapter(index=len(chapters),
                                    title="第 %d–%d 页" % (start, end),
                                    blocks=_blocks(groups[group])))
    book = Book(path=path, format="pdf", title=title or
                os.path.splitext(os.path.basename(path))[0],
                author=author, pages=pages or len(page_lines))
    book.chapters = [chapter for chapter in chapters if chapter.blocks]
    if not book.chapters:
        raise EbookError("external", "PDF 没有可用文本", "确认文件完整")
    return finalize(book)


def _blocks(paragraphs):
    return [Block(type="p", text=paragraph)
            for paragraph in paragraphs if paragraph.strip()]
