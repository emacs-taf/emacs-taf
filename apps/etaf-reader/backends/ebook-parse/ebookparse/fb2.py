"""FictionBook (FB2) extraction."""

import base64
import os
import re
from xml.etree import ElementTree

from .assets import write_asset
from .detect import decode_bytes, declared_charset, localname
from .errors import EbookError, unreadable
from .model import Block, Book, Chapter, finalize

DOCTYPE_RE = re.compile(r"<!DOCTYPE[^>]*>", re.IGNORECASE)
ENTITIES = {"&nbsp;": " ", "&mdash;": "—", "&ndash;": "–", "&hellip;": "…",
            "&lsquo;": "‘", "&rsquo;": "’", "&ldquo;": "“", "&rdquo;": "”",
            "&copy;": "©", "&reg;": "®", "&trade;": "™", "&deg;": "°",
            "&laquo;": "«", "&raquo;": "»", "&bull;": "•", "&middot;": "·"}


def _prepare(markup):
    markup = DOCTYPE_RE.sub("", markup)
    for entity, character in ENTITIES.items():
        markup = markup.replace(entity, character)
    return markup


def _text(element):
    return " ".join("".join(element.itertext()).split())


def _href(element):
    for key, value in element.attrib.items():
        if localname(key) == "href":
            return value
    return ""


def _title(element):
    if element is None:
        return ""
    parts = []
    for child in element.iter():
        if localname(child.tag) == "p" and child.text:
            parts.append(child.text.strip())
    return " ".join(part for part in parts if part)


def _epigraph_blocks(element):
    blocks = []
    for child in element:
        name = localname(child.tag)
        if name == "p":
            blocks.append(Block(type="quote", text=_text(child)))
        elif name in ("poem", "cite", "epigraph"):
            blocks.extend(_epigraph_blocks(child))
    return blocks


def _direct_blocks(element, binaries, media_dir, media_prefix):
    blocks = []
    for child in element:
        name = localname(child.tag)
        if name == "title" or name == "section":
            continue
        if name == "subtitle":
            blocks.append(Block(type="h2", text=_text(child)))
        elif name == "p":
            blocks.append(Block(type="p", text=_text(child)))
        elif name in ("poem", "stanza", "v"):
            text = " ".join(part for part in [_text(child)] if part)
            if text:
                blocks.append(Block(type="p", text=text))
        elif name in ("epigraph", "cite"):
            blocks.extend(_epigraph_blocks(child))
        elif name == "image":
            source = _href(child)
            block = Block(type="img", src=source.lstrip("#"))
            if media_dir and block.src in binaries:
                content_type, data = binaries[block.src]
                block.src = write_asset(data, block.src + _extension(content_type),
                                        media_dir, media_prefix)
            if block.src:
                blocks.append(block)
        elif name == "table":
            for row in child.iter():
                if localname(row.tag) == "tr":
                    cells = [_text(cell) for cell in row
                             if localname(cell.tag) in ("td", "th")]
                    if any(cells):
                        blocks.append(Block(type="p",
                                            text="  |  ".join(cells)))
    return [block for block in blocks
            if block.type != "img" or block.src]


def _extension(content_type):
    return {"image/png": ".png", "image/jpeg": ".jpg",
            "image/gif": ".gif", "image/svg+xml": ".svg"}.get(
                content_type, ".bin")


def _parse_binaries(root):
    binaries = {}
    for element in root.iter():
        if localname(element.tag) != "binary":
            continue
        identifier = element.get("id")
        if not identifier:
            continue
        try:
            data = base64.b64decode((element.text or "").strip())
        except (ValueError, TypeError):
            continue
        binaries[identifier] = (element.get("content-type", ""), data)
    return binaries


def _CJK(text):
    return any("\u3400" <= char <= "\u9fff" or "\uf900" <= char <= "\ufaff"
               or "\u3040" <= char <= "\u30ff" or "\uac00" <= char <= "\ud7af"
               for char in text)


def _join_names(parts):
    if any(_CJK(part) for part in parts):
        return "".join(parts)
    return " ".join(parts)


def parse(path, media_dir=None, media_prefix="images/"):
    """Parse the FB2 file at PATH."""
    with open(path, "rb") as handle:
        data = handle.read()
    markup = _prepare(decode_bytes(data, declared_charset(data)))
    try:
        root = ElementTree.fromstring(markup)
    except ElementTree.ParseError as error:
        raise unreadable(path, "FB2 XML 解析失败: %s" % error)
    binaries = _parse_binaries(root)

    title = author = language = ""
    cover_source = ""
    for element in root.iter():
        name = localname(element.tag)
        if name == "book-title" and not title:
            title = _text(element)
        elif name == "lang" and not language:
            language = _text(element)
        elif name == "author" and not author:
            parts = []
            for field in element:
                field_name = localname(field.tag)
                if field_name in ("first-name", "middle-name", "last-name",
                                  "nickname") and (field.text or "").strip():
                    parts.append(field.text.strip())
            author = _join_names(parts)
        elif name == "coverpage" and not cover_source:
            for child in element.iter():
                if localname(child.tag) == "image":
                    cover_source = _href(child).lstrip("#")

    book = Book(path=path, format="fb2", title=title, author=author,
                language=language)
    if cover_source:
        book.has_cover = True
        book.cover_source = cover_source
        if media_dir and cover_source in binaries:
            content_type, data = binaries[cover_source]
            book.cover_file = write_asset(
                data, cover_source + _extension(content_type), media_dir,
                "", name="cover")

    chapters = []
    for element in root:
        if localname(element.tag) != "body":
            continue
        for section in element:
            if localname(section.tag) == "section":
                _walk_section(section, [], chapters, binaries, media_dir,
                              media_prefix)
    if not chapters:
        raise EbookError("external", "FB2 没有可读章节", "确认文件结构完整")
    book.chapters = chapters
    if not book.title:
        book.title = os.path.splitext(os.path.basename(path))[0]
    return finalize(book)


def _walk_section(section, parents, chapters, binaries, media_dir,
                  media_prefix):
    title = ""
    for child in section:
        if localname(child.tag) == "title":
            title = _title(child)
            break
    blocks = _direct_blocks(section, binaries, media_dir, media_prefix)
    path_parts = [part for part in parents + [title] if part]
    if title or any(block.text.strip() for block in blocks):
        display = " · ".join(path_parts) or ("第 %d 章" % (len(chapters) + 1))
        chapters.append(Chapter(index=len(chapters), title=display,
                                blocks=blocks))
    for child in section:
        if localname(child.tag) == "section":
            _walk_section(child, parents + [title] if title else parents,
                          chapters, binaries, media_dir, media_prefix)
