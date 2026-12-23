"""HTML (and XHTML) to normalized blocks.

One pragmatic converter serves EPUB spine documents, standalone HTML files and
any embedded markup.  It keeps block structure (headings, paragraphs, quotes,
code, rules, images, lists and flattened tables) and simple inline emphasis
(bold/italic/code) as offset-exact runs; anything else degrades to its text.
"""

import re

from .model import Block, Run

SKIP_TAGS = {"script", "style", "head", "svg", "math", "template",
             "noscript", "nav", "rt", "rp", "iframe", "object", "embed"}
HEADINGS = {"h1", "h2", "h3", "h4", "h5", "h6"}
BLOCK_BOUNDARY = {"div", "section", "article", "aside", "header", "footer",
                  "main", "figure", "figcaption", "dl", "dt", "dd", "center",
                  "body", "html", "form", "fieldset", "table", "thead",
                  "tbody", "tfoot", "tr"}
INLINE_STYLES = {"b": "bold", "strong": "bold",
                 "i": "italic", "em": "italic",
                 "code": "code", "tt": "code", "kbd": "code", "samp": "code"}
INLINE_PLAIN = {"sup", "sub", "a", "span", "small", "mark", "u", "s", "del",
                "ins", "time", "cite", "q", "abbr", "label", "font", "big",
                "strike", "var", "dfn"}

BREAK = "\u0001"  # an explicit line break inside the active block
WHITESPACE = " \t\r\n\f\v"


def normalize_mapped(raw, keep_whitespace=False):
    """Return (text, offsets) where offsets[i] is raw's index for text[i].

    Without KEEP_WHITESPACE: runs of whitespace collapse to one space, leading
    and trailing whitespace is dropped, and the BREAK sentinel becomes \\n.
    """
    out = []
    offsets = []
    pending_space = False
    for index, char in enumerate(raw):
        if keep_whitespace:
            out.append("\n" if char == BREAK else char)
            offsets.append(index)
            continue
        if char == BREAK:
            if pending_space and out and out[-1] != "\n":
                out.append(" ")
                offsets.append(index)
            pending_space = False
            if out and out[-1] == "\n":
                continue
            out.append("\n")
            offsets.append(index)
            continue
        if char in WHITESPACE:
            pending_space = True
            continue
        if pending_space and out and out[-1] not in ("\n", " "):
            out.append(" ")
            offsets.append(index)
        pending_space = False
        out.append(char)
        offsets.append(index)
    while out and out[-1] in WHITESPACE:
        out.pop()
        offsets.pop()
    return "".join(out), offsets


def pieces_to_runs(text, offsets, pieces):
    """Convert (start_raw, end_raw, style) PIECES into Runs in TEXT."""
    if not any(style for _, _, style in pieces):
        return []
    runs = []
    for start_raw, end_raw, style in pieces:
        start = _lower_bound(offsets, start_raw)
        end = _lower_bound(offsets, end_raw)
        if end <= start:
            continue
        chunk = text[start:end]
        if not chunk:
            continue
        if runs and runs[-1].style == style and runs[-1].end == start:
            runs[-1].text += chunk
            runs[-1].end = end
        else:
            runs.append(Run(text=chunk, style=style, start=start, end=end))
    return runs


def _lower_bound(offsets, value):
    low, high = 0, len(offsets)
    while low < high:
        middle = (low + high) // 2
        if offsets[middle] < value:
            low = middle + 1
        else:
            high = middle
    return low


class HtmlBlocks(object):
    """Collect normalized blocks from an HTML document."""

    def __init__(self, resolve=None):
        self.resolve = resolve
        self.blocks = []
        self.title = ""
        self._skip = 0
        self._title_mode = False
        self._title_parts = []
        self._pieces = []          # (text, style) runs of the active block
        self._type = None          # active block type
        self._quote = 0            # blockquote depth
        self._pre = False
        self._styles = []          # stack of style sets for inline tags
        self._lists = []           # stack of [ordered, counter]
        self._prefix = ""          # list marker for the active block

    # -------------------------------------------------------------- public

    def feed(self, markup):
        from html.parser import HTMLParser

        owner = self

        class Parser(HTMLParser):
            def handle_starttag(self, tag, attrs):
                owner._start(tag, dict(attrs))

            def handle_startendtag(self, tag, attrs):
                owner._start(tag, dict(attrs))

            def handle_endtag(self, tag):
                owner._end(tag)

            def handle_data(self, data):
                owner._data(data)

        parser = Parser(convert_charrefs=True)
        parser.feed(markup)
        parser.close()
        self._flush()
        return self.blocks

    def text(self):
        """Return the block text joined the way a chapter projection does."""
        return "\n".join(block.text for block in self.blocks)

    # -------------------------------------------------------------- state

    def _style(self):
        parts = set()
        for level in self._styles:
            parts.update(level)
        return " ".join(sorted(parts))

    def _start_block(self, block_type):
        if self._type is None:
            self._type = block_type
            self._pieces = []

    def _add(self, text):
        if not text:
            return
        style = self._style()
        if self._pieces and self._pieces[-1][1] == style:
            self._pieces[-1][0] += text
        else:
            self._pieces.append([text, style])

    def _flush(self):
        block_type = self._type
        pieces = self._pieces
        prefix = self._prefix
        self._type = None
        self._pieces = []
        self._prefix = ""
        if block_type is None:
            return
        if prefix:
            pieces = [[prefix, ""]] + pieces
        raw = "".join(piece for piece, _ in pieces)
        text, offsets = normalize_mapped(raw, keep_whitespace=self._pre)
        if not text.strip():
            return
        runs = self._runs(pieces, text, offsets)
        if block_type == "p" and self._quote:
            block_type = "quote"
        block = Block(type=block_type, text=text)
        if runs:
            block.runs = runs
        self.blocks.append(block)

    @staticmethod
    def _runs(pieces, text, offsets):
        # Pieces are consecutive in the raw text, so walk them in order.
        spans = []
        cursor = 0
        for piece, style in pieces:
            spans.append((cursor, cursor + len(piece), style))
            cursor += len(piece)
        return pieces_to_runs(text, offsets, spans)

    # -------------------------------------------------------------- events

    def _start(self, tag, attrs):
        tag = tag.lower()
        if tag == "title":
            self._title_mode = True
            self._title_parts = []
            return
        if tag in SKIP_TAGS:
            self._skip += 1
            return
        if self._skip:
            return
        if tag == "br":
            if self._type is None:
                self._start_block("p")
            self._add(BREAK)
            return
        if tag == "hr":
            self._flush()
            if not (self.blocks and self.blocks[-1].type == "hr"):
                self.blocks.append(Block(type="hr"))
            return
        if tag == "img":
            source = (attrs.get("src") or "").strip()
            if self.resolve and source:
                source = self.resolve(source) or ""
            if not source or source.startswith(("http://", "https://",
                                                "data:", "//")):
                return
            self._flush()
            self.blocks.append(Block(type="img", src=source,
                                     alt=attrs.get("alt", "") or ""))
            return
        if tag in HEADINGS:
            self._flush()
            self._start_block(tag)
            return
        if tag == "p":
            self._flush()
            self._start_block("p")
            return
        if tag in BLOCK_BOUNDARY:
            self._flush()
            return
        if tag == "blockquote":
            self._flush()
            self._quote += 1
            return
        if tag == "pre":
            self._flush()
            self._pre = True
            self._start_block("pre")
            return
        if tag in ("ul", "ol"):
            self._lists.append([tag == "ol", 0])
            return
        if tag == "li":
            self._flush()
            if self._lists:
                self._lists[-1][1] += 1
                ordered, counter = self._lists[-1]
                self._prefix = ("%d. " % counter) if ordered else "• "
            self._start_block("p")
            return
        if tag in ("td", "th"):
            if self._type is not None and self._pieces:
                self._add("  |  ")
            else:
                self._start_block("p")
            return
        if tag in INLINE_STYLES:
            self._styles.append({INLINE_STYLES[tag]})
            return
        if tag in INLINE_PLAIN:
            self._styles.append(set())
            return
        # Unknown tags keep their text without extra styling.

    def _end(self, tag):
        tag = tag.lower()
        if tag == "title":
            self._title_mode = False
            self.title = " ".join("".join(self._title_parts).split())
            return
        if tag in SKIP_TAGS:
            if self._skip:
                self._skip -= 1
            return
        if self._skip:
            return
        if tag in HEADINGS or tag in ("p", "li"):
            self._flush()
            return
        if tag == "pre":
            self._flush()
            self._pre = False
            return
        if tag == "blockquote":
            self._quote = max(0, self._quote - 1)
            return
        if tag in ("ul", "ol"):
            if self._lists:
                self._lists.pop()
            return
        if tag in INLINE_STYLES or tag in INLINE_PLAIN:
            if self._styles:
                self._styles.pop()
            return

    def _data(self, data):
        if self._title_mode:
            self._title_parts.append(data)
            return
        if self._skip or not data:
            return
        if self._type is None:
            self._start_block("pre" if self._pre else "p")
        self._add(data)


def html_to_blocks(markup, resolve=None):
    """Convert MARKUP into blocks and return (blocks, document title)."""
    converter = HtmlBlocks(resolve=resolve)
    blocks = converter.feed(markup)
    return blocks, converter.title


def strip_tags(markup):
    """Return the plain text of a small markup fragment."""
    converter = HtmlBlocks()
    converter.feed(markup)
    return converter.text()
