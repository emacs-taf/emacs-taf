"""The normalized book model shared by every format extractor.

A book is an ordered list of chapters; a chapter is an ordered list of blocks.
The chapter also carries a plain-text projection built from its blocks: an
annotation anchors on (chapter index, code point offset, code point length)
inside that projection, so it survives every re-render and re-layout.

Projection rule: ``text = "\\n".join(block.text for block in blocks)``.  A
text-bearing block records its ``[start, end)`` range in the projection; an
image or rule block contributes an empty line.  Offsets are Python string
indices, i.e. Unicode code points.
"""

from dataclasses import dataclass, field


#: Block types emitted by the extractors.
BLOCK_TYPES = ("h1", "h2", "h3", "h4", "h5", "h6",
               "p", "quote", "pre", "img", "hr")


@dataclass
class Run:
    """A styled span inside one block, used for emphasis.

    START/END are offsets inside the owning block's text.
    """

    text: str
    style: str = ""  # "", "bold", "italic", "code", "bold italic"
    start: int = 0
    end: int = 0

    def to_dict(self):
        payload = {"text": self.text, "start": self.start, "end": self.end}
        if self.style:
            payload["style"] = self.style
        return payload


@dataclass
class Block:
    """One structural block of a chapter."""

    type: str = "p"
    text: str = ""
    runs: list = field(default_factory=list)
    src: str = ""   # image source (container path or extract-relative path)
    alt: str = ""
    start: int = 0  # projection offset; filled by `finalize`
    end: int = 0

    def to_dict(self, with_runs=True):
        payload = {"type": self.type, "text": self.text,
                   "start": self.start, "end": self.end}
        if with_runs and self.runs:
            payload["runs"] = [run.to_dict() for run in self.runs]
        if self.type == "img":
            payload["src"] = self.src
            if self.alt:
                payload["alt"] = self.alt
        return payload


@dataclass
class Chapter:
    """One chapter with its blocks and their plain-text projection."""

    index: int = 0
    title: str = ""
    blocks: list = field(default_factory=list)
    text: str = ""
    source: str = ""  # container path (EPUB entry, page range, ...)

    def finalize(self):
        """Fill every block's projection range and build the chapter text."""
        cursor = 0
        pieces = []
        for position, block in enumerate(self.blocks):
            if position:
                cursor += 1  # the "\n" join separator
            block.start = cursor
            cursor += len(block.text)
            block.end = cursor
            pieces.append(block.text)
        self.text = "\n".join(pieces)
        return self

    def to_dict(self, with_blocks=True, with_runs=True):
        payload = {"index": self.index, "title": self.title,
                   "chars": len(self.text)}
        if with_blocks:
            payload["text"] = self.text
            payload["blocks"] = [b.to_dict(with_runs=with_runs)
                                 for b in self.blocks]
        return payload


@dataclass
class Book:
    """A parsed book; ``chapters`` may be empty for metadata-only reads."""

    path: str = ""
    format: str = ""
    title: str = ""
    author: str = ""
    language: str = ""
    identifier: str = ""
    chapters: list = field(default_factory=list)
    has_cover: bool = False
    cover_source: str = ""  # container path of the cover image
    cover_file: str = ""    # written cover file name after extraction
    declared_chapters: int = 0  # chapters known without parsing every one
    mtime: float = 0.0
    size: int = 0
    pages: int = 0  # PDF page count; 0 when unknown
    warnings: list = field(default_factory=list)

    @property
    def chars(self):
        return sum(len(chapter.text) for chapter in self.chapters)

    def to_dict(self):
        return {
            "path": self.path,
            "format": self.format,
            "title": self.title,
            "author": self.author,
            "language": self.language,
            "identifier": self.identifier,
            "chapters": len(self.chapters) or self.declared_chapters,
            "chars": self.chars,
            "has_cover": self.has_cover,
            "cover": self.cover_file,
            "pages": self.pages,
            "partial": bool(self.declared_chapters and not self.chapters),
            "mtime": self.mtime,
            "size": self.size,
        }


def finalize(book):
    """Finalize every chapter of BOOK and return it."""
    for chapter in book.chapters:
        chapter.finalize()
    return book


def make_chapter(index, title, blocks, source=""):
    return Chapter(index=index, title=title, blocks=blocks,
                   source=source).finalize()


def plain_paragraphs(text):
    """Split TEXT into paragraph strings using blank lines, or lines.

    Chinese TXT novels often hold one paragraph per line without blank
    separators; the fallback then treats every non-empty line as a paragraph.
    """
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    blocks = normalized.split("\n\n")
    if len(blocks) > 1:
        paragraphs = []
        for block in blocks:
            lines = [line.strip() for line in block.split("\n")]
            joined = "\n".join(line for line in lines if line)
            if joined:
                paragraphs.append(joined)
        return paragraphs
    return [line.strip() for line in normalized.split("\n") if line.strip()]
