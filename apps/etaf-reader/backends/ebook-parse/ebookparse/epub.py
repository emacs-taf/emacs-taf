"""EPUB (2 and 3) extraction.

EPUB is an unzipped OCF container: META-INF/container.xml points at the OPF
package document, whose manifest/spine describe the reading order.  Chapter
documents convert through the shared HTML converter; TOC labels come from the
EPUB 3 navigation document or the EPUB 2 NCX, whichever exists.
"""

import posixpath
import re
import zipfile
from xml.etree import ElementTree

from .assets import write_asset
from .detect import decode_bytes, declared_charset, localname, zip_join
from .errors import EbookError, unreadable
from .htmltext import html_to_blocks
from .model import Book, Chapter, finalize

XHTML_TYPES = ("application/xhtml+xml", "text/html", "application/xml",
               "text/xml")


def _read(zf, name):
    try:
        return zf.read(name)
    except KeyError:
        return None


def _text(element):
    return " ".join("".join(element.itertext()).split())


def _parse_opf(data):
    """Return the OPF facts: metadata, manifest, spine, ids."""
    try:
        root = ElementTree.fromstring(data)
    except ElementTree.ParseError as error:
        raise EbookError("external", "OPF 解析失败: %s" % error,
                         "确认 EPUB 未被加密或损坏")
    metadata = {}
    manifest = {}
    spine = []
    nav_id = ncx_id = cover_id = None
    for child in root:
        name = localname(child.tag)
        if name == "metadata":
            for entry in child:
                key = localname(entry.tag)
                value = _text(entry)
                if key in ("title", "creator", "language", "identifier",
                           "publisher", "date"):
                    if key == "creator" and key in metadata:
                        metadata[key] += ", " + value
                    elif key not in metadata:
                        metadata[key] = value
                if key == "meta":
                    meta_name = (entry.get("name") or "").lower()
                    if meta_name == "cover":
                        cover_id = entry.get("content")
        elif name == "manifest":
            for entry in child:
                item_id = entry.get("id")
                href = entry.get("href") or ""
                properties = (entry.get("properties") or "").split()
                item = {"href": href,
                        "media_type": (entry.get("media-type") or "").lower(),
                        "properties": properties}
                manifest[item_id] = item
                if "nav" in properties:
                    nav_id = item_id
                if "cover-image" in properties:
                    cover_id = item_id
                if item["media_type"] == "application/x-dtbncx+xml":
                    ncx_id = item_id
        elif name == "spine":
            ncx_id = child.get("toc") or ncx_id
            for entry in child:
                if localname(entry.tag) != "itemref":
                    continue
                spine.append({"idref": entry.get("idref"),
                              "linear": (entry.get("linear") or "yes").lower()})
        elif name == "guide":
            for entry in child:
                if (entry.get("type") or "") == "cover":
                    cover_id = cover_id or _guide_cover_id(manifest, entry.get("href"))
    return metadata, manifest, spine, nav_id, ncx_id, cover_id


def _guide_cover_id(manifest, href):
    if not href:
        return None
    for item_id, item in manifest.items():
        if item["href"] == href:
            return item_id
    return None


def _opf_path(zf):
    container = _read(zf, "META-INF/container.xml")
    if container is None:
        raise EbookError("external", "缺少 META-INF/container.xml",
                         "确认是有效的 EPUB；不支持的加密格式会报 blocked")
    try:
        root = ElementTree.fromstring(container)
    except ElementTree.ParseError as error:
        raise unreadable("EPUB", "container.xml 解析失败: %s" % error)
    for element in root.iter():
        if localname(element.tag) == "rootfile":
            path = element.get("full-path")
            if path:
                return path
    raise EbookError("external", "container.xml 没有 rootfile", "EPUB 结构不完整")


def _toc_labels(zf, opf_dir, manifest, nav_id, ncx_id):
    """Return {zip path: label} from the navigation document or NCX."""
    labels = {}
    if nav_id and nav_id in manifest:
        item = manifest[nav_id]
        nav_path = zip_join(opf_dir, item["href"])
        data = _read(zf, nav_path)
        if data:
            markup = decode_bytes(data, declared_charset(data))
            try:
                root = ElementTree.fromstring(markup)
            except ElementTree.ParseError:
                root = None
            if root is not None:
                nav_dir = posixpath.dirname(nav_path)
                for element in root.iter():
                    if localname(element.tag) == "a":
                        href = element.get("href") or ""
                        label = _text(element)
                        if href and label:
                            target = zip_join(nav_dir, href.split("#")[0])
                            labels.setdefault(target, label)
    if ncx_id and ncx_id in manifest:
        item = manifest[ncx_id]
        ncx_path = zip_join(opf_dir, item["href"])
        data = _read(zf, ncx_path)
        if data:
            markup = decode_bytes(data, declared_charset(data))
            try:
                root = ElementTree.fromstring(markup)
            except ElementTree.ParseError:
                root = None
            if root is not None:
                ncx_dir = posixpath.dirname(ncx_path)
                for element in root.iter():
                    if localname(element.tag) == "navPoint":
                        label = ""
                        target = ""
                        for part in element:
                            part_name = localname(part.tag)
                            if part_name == "navLabel":
                                label = _text(part)
                            elif part_name == "content":
                                target = part.get("src") or ""
                        if label and target:
                            target = zip_join(ncx_dir, target.split("#")[0])
                            labels.setdefault(target, label)
    return labels


def _entry_markup(zf, entry):
    data = _read(zf, entry)
    if data is None:
        return None
    return decode_bytes(data, declared_charset(data))


def _first_heading(blocks):
    for block in blocks:
        if block.type.startswith("h") and block.text.strip():
            return block.text.strip()
    return ""


def parse(path, metadata_only=False, media_dir=None, media_prefix="images/",
          cover_dir=None):
    """Parse the EPUB at PATH into a Book."""
    try:
        zf = zipfile.ZipFile(path)
    except (zipfile.BadZipFile, OSError) as error:
        raise unreadable(path, "不是有效的 ZIP/EPUB: %s" % error)
    with zf:
        opf_path = _opf_path(zf)
        opf_dir = posixpath.dirname(opf_path)
        data = _read(zf, opf_path)
        if data is None:
            raise EbookError("external", "OPF 不存在: %s" % opf_path,
                             "EPUB 结构不完整")
        metadata, manifest, spine, nav_id, ncx_id, cover_id = _parse_opf(data)
        book = Book(path=path, format="epub",
                    title=metadata.get("title", ""),
                    author=metadata.get("creator", ""),
                    language=metadata.get("language", ""),
                    identifier=metadata.get("identifier", ""))
        cover_item = manifest.get(cover_id) if cover_id else None
        if cover_item:
            book.has_cover = True
            book.cover_source = zip_join(opf_dir, cover_item["href"])
        if metadata_only:
            book.declared_chapters = sum(
                1 for ref in spine
                if ref["linear"] == "yes"
                and manifest.get(ref["idref"], {}).get("media_type") in XHTML_TYPES)
            return book
        labels = _toc_labels(zf, opf_dir, manifest, nav_id, ncx_id)
        chapters = []
        index = 0
        for ref in spine:
            if ref["linear"] != "yes":
                continue
            item = manifest.get(ref["idref"])
            if not item or item["media_type"] not in XHTML_TYPES:
                continue
            entry = zip_join(opf_dir, item["href"])
            markup = _entry_markup(zf, entry)
            if markup is None:
                continue
            entry_dir = posixpath.dirname(entry)

            def resolve(source, entry_dir=entry_dir):
                if source.startswith(("http://", "https://", "data:", "//")):
                    return None
                return zip_join(entry_dir, source.split("#")[0])

            blocks, doc_title = html_to_blocks(markup, resolve=resolve)
            if media_dir:
                blocks = _extract_media(zf, blocks, media_dir, media_prefix)
            if not any(block.text.strip() for block in blocks):
                continue
            title = (labels.get(entry) or _first_heading(blocks)
                     or doc_title or ("第 %d 章" % (index + 1)))
            chapters.append(Chapter(index=index, title=title, blocks=blocks,
                                    source=entry))
            index += 1
        if not chapters:
            encryption = _read(zf, "META-INF/encryption.xml")
            if encryption is not None:
                raise EbookError(
                    "blocked", "EPUB 内容被加密（DRM 或字体混淆）",
                    "本工具不处理 DRM；去掉加密后再试")
            raise EbookError("external", "EPUB 没有任何可读章节",
                             "确认这是完整的 EPUB 文件")
        book.chapters = chapters
        if cover_dir and book.has_cover:
            _write_cover(zf, book, cover_dir)
        return finalize(book)


def _extract_media(zf, blocks, media_dir, media_prefix):
    for block in blocks:
        if block.type != "img" or not block.src:
            continue
        data = _read(zf, block.src)
        if data is None:
            continue
        block.src = write_asset(data, block.src, media_dir, media_prefix)
    return blocks


def _write_cover(zf, book, cover_dir):
    data = _read(zf, book.cover_source)
    if data is None:
        book.has_cover = False
        return
    import os

    from .assets import image_extension

    name = "cover" + image_extension(data, book.cover_source)
    os.makedirs(cover_dir, exist_ok=True)
    with open(os.path.join(cover_dir, name), "wb") as handle:
        handle.write(data)
    book.cover_file = name
