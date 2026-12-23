"""Format detection and text decoding helpers."""

import os
import posixpath
import re
import zipfile

from .errors import EbookError, not_found, unsupported

#: Extension -> normalized format name.
EXTENSIONS = {
    ".epub": "epub",
    ".txt": "txt",
    ".text": "txt",
    ".md": "markdown",
    ".markdown": "markdown",
    ".html": "html",
    ".htm": "html",
    ".xhtml": "html",
    ".fb2": "fb2",
    ".pdf": "pdf",
}

SUPPORTED_EXTENSIONS = tuple(sorted(EXTENSIONS))


def stat_file(path):
    """Return (mtime, size) or signal notfound."""
    if not os.path.isfile(path):
        raise not_found(path)
    info = os.stat(path)
    return info.st_mtime, info.st_size


def detect(path):
    """Return the normalized format name of PATH."""
    stat_file(path)
    extension = os.path.splitext(path)[1].lower()
    if extension in EXTENSIONS:
        return EXTENSIONS[extension]
    # A file without an extension may still be an EPUB container.
    if zipfile.is_zipfile(path):
        return "epub"
    raise unsupported(path)


# ---------------------------------------------------------------- decoding

def decode_bytes(data, declared=None):
    """Decode DATA using DECLARED charset when given, else probe.

    Probe order: declared -> BOM -> UTF-8 -> GB18030 -> Latin-1.  GB18030 is
    tried before Latin-1 because it covers every byte sequence and is the
    common legacy Chinese encoding.
    """
    if declared:
        try:
            return data.decode(declared)
        except (LookupError, UnicodeDecodeError):
            pass
    if data.startswith(b"\xef\xbb\xbf"):
        return data.decode("utf-8-sig")
    if data.startswith(b"\xff\xfe") or data.startswith(b"\xfe\xff"):
        return data.decode("utf-16")
    for encoding in ("utf-8", "gb18030"):
        try:
            return data.decode(encoding)
        except UnicodeDecodeError:
            continue
    return data.decode("latin-1", "replace")


CHARSET_RE = re.compile(
    rb"""(?:charset\s*=\s*["']?\s*|encoding\s*=\s*["'])([A-Za-z0-9._-]+)""",
    re.IGNORECASE)


def declared_charset(data):
    """Return the charset named in the first bytes of an XML/HTML document."""
    head = data[:2048]
    match = CHARSET_RE.search(head)
    return match.group(1).decode("ascii", "replace") if match else None


def read_text(path):
    """Read PATH as text with the shared probe order."""
    with open(path, "rb") as handle:
        data = handle.read()
    return normalize_text(decode_bytes(data, declared_charset(data)))


def normalize_text(text):
    """Normalize line endings and strip NUL padding."""
    return text.replace("\r\n", "\n").replace("\r", "\n").replace("\x00", "")


# ---------------------------------------------------------------- archives

def zip_join(base, href):
    """Resolve HREF relative to archive directory BASE, URL-decoded."""
    from urllib.parse import unquote

    href = unquote(href)
    if base:
        return posixpath.normpath(posixpath.join(base, href))
    return posixpath.normpath(href)


def localname(tag):
    """Return the local name of an ElementTree tag."""
    return tag.rsplit("}", 1)[-1] if tag else ""
