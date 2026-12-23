"""ebookparse — parse local ebooks into one exchangeable structure.

Public entry points:

    load(path, metadata_only=False, timeout=..., media_dir=None,
         media_prefix="images/", cover_dir=None) -> Book
    search(book, query, limit=50, case_sensitive=False) -> list of matches

The CLI in ``scripts/ebook_parse.py`` is the supported interface for the Pi
skill and for the etaf-reader application.
"""

from .detect import detect, stat_file  # noqa: F401
from .errors import ERROR_CODES, EbookError  # noqa: F401
from .model import Book, Block, Chapter, Run, finalize  # noqa: F401

from . import epub, fb2, pdf, plaintext

VERSION = "0.1.0"


def load(path, metadata_only=False, timeout=120, media_dir=None,
         media_prefix="images/", cover_dir=None):
    """Parse PATH into a Book; the format comes from its extension/content."""
    fmt = detect(path)
    if fmt == "epub":
        book = epub.parse(path, metadata_only=metadata_only,
                          media_dir=media_dir, media_prefix=media_prefix,
                          cover_dir=cover_dir)
    elif fmt == "txt":
        book = plaintext.txt_book(path)
    elif fmt == "markdown":
        book = plaintext.markdown_book(path, media_dir=media_dir,
                                       media_prefix=media_prefix)
    elif fmt == "html":
        book = plaintext.html_book(path, media_dir=media_dir,
                                   media_prefix=media_prefix)
    elif fmt == "fb2":
        book = fb2.parse(path, media_dir=media_dir, media_prefix=media_prefix)
    elif fmt == "pdf":
        book = pdf.parse(path, metadata_only=metadata_only, timeout=timeout,
                         media_dir=media_dir, media_prefix=media_prefix)
    else:  # pragma: no cover - detect() already rejects unknown formats
        raise EbookError("usage", "不支持的格式: %s" % path)
    mtime, size = stat_file(path)
    book.mtime = mtime
    book.size = size
    return book


def search(book, query, limit=50, case_sensitive=False):
    """Return matches of QUERY in BOOK's chapters, in reading order."""
    matches = []
    if not query:
        return matches
    needle = query if case_sensitive else query.lower()
    for chapter in book.chapters:
        haystack = chapter.text if case_sensitive else chapter.text.lower()
        start = haystack.find(needle)
        while start >= 0 and len(matches) < limit:
            matches.append(match_dict(chapter, start, len(query)))
            start = haystack.find(needle, start + max(1, len(needle)))
        if len(matches) >= limit:
            break
    return matches


def match_dict(chapter, start, length):
    """Return one stable match record for a chapter range."""
    text = chapter.text
    window_start = max(0, start - 30)
    window_end = min(len(text), start + length + 30)
    snippet = " ".join(text[window_start:window_end].split())
    return {
        "chapter": chapter.index,
        "title": chapter.title,
        "start": start,
        "end": start + length,
        "snippet": snippet,
    }
