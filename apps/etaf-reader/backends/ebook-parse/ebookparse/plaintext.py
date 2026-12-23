"""TXT, Markdown and standalone HTML books.

Text files become chapters by detecting common heading lines; Markdown keeps
its headings, quotes, code, rules, lists and images; HTML reuses the shared
converter.  All three are cheap enough to parse completely on every read.
"""

import os
import re

from .assets import write_asset
from .detect import decode_bytes, declared_charset, read_text
from .htmltext import html_to_blocks
from .model import Block, Book, Chapter, Run, finalize, plain_paragraphs

#: A conservative heading detector for TXT novels (Chinese and English).
HEADING_RE = re.compile(
    r"^\s*(?:"
    r"第\s*[0-9零〇一二三四五六七八九十百千万两]{1,8}\s*[章回节卷篇部集]"
    r"|楔子|序章|序言|引子|前言|后记|尾声|终章|结局|番外"
    r"|Chapter\s+[0-9IVXLC]+|CHAPTER\s+[0-9IVXLC]+|Part\s+[0-9IVXLC]+"
    r")",
    re.IGNORECASE)

SENTENCE_END = "。！？!?…．.；;:：”）)】」』\"'"


def looks_like_heading(line):
    """Return non-nil when LINE is short and starts like a chapter heading.

    A sentence ending in punctuation is prose that merely starts with a
    chapter-like prefix (PDF line joining produces those), so reject it.
    """
    stripped = line.strip()
    if not stripped or len(stripped) > 40:
        return False
    if stripped[-1] in "。！？!?…．.；;:：,，、”’)":
        return False
    return bool(HEADING_RE.match(stripped))


def split_text_chapters(text):
    """Return [(title, body)] splitting TEXT at detected headings.

    A single chapter keyed by an empty title when no heading repeats.
    """
    lines = text.split("\n")
    marks = [position for position, line in enumerate(lines)
             if looks_like_heading(line)]
    if len(marks) < 2:
        return [("", text)]
    chapters = []
    if marks[0] > 0:
        preface = "\n".join(lines[:marks[0]]).strip()
        if len(preface) > 120:
            chapters.append(("卷首", preface))
    for position, start in enumerate(marks):
        end = marks[position + 1] if position + 1 < len(marks) else len(lines)
        title = lines[start].strip()
        body = "\n".join(lines[start + 1:end]).strip()
        chapters.append((title, body))
    return chapters


def _paragraph_blocks(text):
    return [Block(type="p", text=paragraph)
            for paragraph in plain_paragraphs(text)]


def txt_book(path):
    """Parse a plain-text novel."""
    text = read_text(path)
    book = Book(path=path, format="txt")
    stem = os.path.splitext(os.path.basename(path))[0]
    for index, (title, body) in enumerate(split_text_chapters(text)):
        blocks = _paragraph_blocks(body)
        if not blocks:
            continue
        chapter = Chapter(index=len(book.chapters), title=title or stem,
                          blocks=blocks)
        book.chapters.append(chapter)
        if not title:
            break  # a file without heading markers stays one chapter
    if not book.chapters:
        book.chapters = [Chapter(index=0, title=stem,
                                 blocks=_paragraph_blocks(text))]
    book.title = stem
    return finalize(book)


# ------------------------------------------------------------------ markdown

FENCE_RE = re.compile(r"^\s*(```|~~~)")
ATX_RE = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
SETEXT_RE = re.compile(r"^\s*(=+|-{2,})\s*$")
HR_RE = re.compile(r"^\s*(?:[-*_]\s*){3,}$")
LIST_RE = re.compile(r"^(\s*)([-*+]|\d+[.)])\s+(.*)$")
IMAGE_RE = re.compile(r"^!\[([^\]]*)\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)\s*$")
INLINE_RE = re.compile(
    r"(\*\*|__)(.+?)\1|(\*|_)(.+?)\3|`([^`]+)`|\[([^\]]*)\]\([^)]*\)")


def _inline(text):
    """Return (plain text, runs) for one Markdown inline string."""
    output = []
    runs = []
    cursor = 0
    for match in INLINE_RE.finditer(text):
        if match.start() > cursor:
            output.append(text[cursor:match.start()])
        if match.group(1):
            style, chunk = "bold", match.group(2)
        elif match.group(3):
            style, chunk = "italic", match.group(4)
        elif match.group(5) is not None:
            style, chunk = "code", match.group(5)
        else:
            style, chunk = "", match.group(6) or ""
        start = sum(len(part) for part in output)
        output.append(chunk)
        if style and chunk:
            runs.append(Run(text=chunk, style=style, start=start,
                            end=start + len(chunk)))
        cursor = match.end()
    if cursor < len(text):
        output.append(text[cursor:])
    return "".join(output), runs


def markdown_book(path, media_dir=None, media_prefix="images/"):
    """Parse a Markdown document into blocks."""
    text = read_text(path)
    lines = text.split("\n")
    book = Book(path=path, format="markdown")
    blocks = []
    paragraph = []
    quote = []

    def flush_paragraph():
        if not paragraph:
            return
        plain, runs = _inline(" ".join(part.strip() for part in paragraph))
        block = Block(type="p", text=plain)
        if runs and any(run.style for run in runs):
            block.runs = runs
        blocks.append(block)
        paragraph.clear()

    def flush_quote():
        if not quote:
            return
        plain, runs = _inline(" ".join(part.strip() for part in quote))
        block = Block(type="quote", text=plain)
        if runs and any(run.style for run in runs):
            block.runs = runs
        blocks.append(block)
        quote.clear()

    index = 0
    while index < len(lines):
        line = lines[index]
        fence = FENCE_RE.match(line)
        if fence:
            flush_paragraph()
            flush_quote()
            fence_token = fence.group(1)
            body = []
            index += 1
            while index < len(lines) and not lines[index].strip().startswith(fence_token):
                body.append(lines[index])
                index += 1
            blocks.append(Block(type="pre", text="\n".join(body)))
            index += 1
            continue
        atx = ATX_RE.match(line)
        if atx:
            flush_paragraph()
            flush_quote()
            plain, runs = _inline(atx.group(2))
            block = Block(type="h%d" % len(atx.group(1)), text=plain)
            if runs and any(run.style for run in runs):
                block.runs = runs
            blocks.append(block)
            index += 1
            continue
        if (line.strip() and index + 1 < len(lines)
                and SETEXT_RE.match(lines[index + 1])):
            flush_paragraph()
            flush_quote()
            level = "1" if lines[index + 1].strip().startswith("=") else "2"
            blocks.append(Block(type="h" + level, text=line.strip()))
            index += 2
            continue
        if HR_RE.match(line) and line.strip():
            flush_paragraph()
            flush_quote()
            blocks.append(Block(type="hr"))
            index += 1
            continue
        image = IMAGE_RE.match(line)
        if image:
            flush_paragraph()
            flush_quote()
            source = image.group(2)
            if not source.startswith(("http://", "https://", "data:")):
                if media_dir:
                    local = os.path.normpath(
                        os.path.join(os.path.dirname(os.path.abspath(path)),
                                     source))
                    if os.path.isfile(local):
                        with open(local, "rb") as handle:
                            data = handle.read()
                        source = write_asset(data, source, media_dir,
                                             media_prefix)
                blocks.append(Block(type="img", src=source,
                                    alt=image.group(1)))
            index += 1
            continue
        if line.startswith(">"):
            flush_paragraph()
            quote.append(line.lstrip(">").strip())
            index += 1
            continue
        if not line.strip():
            flush_paragraph()
            flush_quote()
            index += 1
            continue
        item = LIST_RE.match(line)
        if item:
            flush_paragraph()
            flush_quote()
            marker = item.group(2)
            prefix = "• " if marker[0] in "-*+" else marker + " "
            blocks.append(Block(type="p", text=prefix + item.group(3).strip()))
            index += 1
            continue
        if line.lstrip().startswith("|") and line.rstrip().endswith("|"):
            flush_paragraph()
            flush_quote()
            cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
            if all(re.fullmatch(r":?-{2,}:?", cell) for cell in cells):
                index += 1
                continue
            blocks.append(Block(type="p", text="  |  ".join(cells)))
            index += 1
            continue
        paragraph.append(line)
        index += 1
    flush_paragraph()
    flush_quote()
    book.chapters = [Chapter(index=0,
                             title=os.path.splitext(os.path.basename(path))[0],
                             blocks=blocks)]
    book.title = _markdown_title(blocks) or book.chapters[0].title
    return finalize(book)


def _markdown_title(blocks):
    for block in blocks:
        if block.type == "h1" and block.text.strip():
            return block.text.strip()
    return ""


# ------------------------------------------------------------------ html

def html_book(path, media_dir=None, media_prefix="images/"):
    """Parse a standalone HTML file."""
    with open(path, "rb") as handle:
        data = handle.read()
    markup = decode_bytes(data, declared_charset(data))
    base = os.path.dirname(os.path.abspath(path))

    def resolve(source):
        if source.startswith(("http://", "https://", "data:", "//", "#")):
            return None
        local = os.path.normpath(os.path.join(base, source.split("#")[0]))
        return local

    blocks, title = html_to_blocks(markup, resolve=resolve)
    if media_dir:
        for block in blocks:
            if block.type == "img" and block.src and os.path.isfile(block.src):
                with open(block.src, "rb") as handle:
                    data = handle.read()
                block.src = write_asset(data, block.src, media_dir, media_prefix)
    book = Book(path=path, format="html")
    stem = os.path.splitext(os.path.basename(path))[0]
    book.chapters = [Chapter(index=0, title=title or stem, blocks=blocks)]
    book.title = title or stem
    return finalize(book)
