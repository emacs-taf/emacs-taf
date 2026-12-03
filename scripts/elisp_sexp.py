#!/usr/bin/env python3
"""Shared Emacs Lisp lexer and lightweight S-expression parser for workspace tools."""
from __future__ import annotations

from dataclasses import dataclass
from typing import Iterator

_WS = ' \t\r\f'
_DELIMS = ' \t\r\n\f()[]\'`,;"'


@dataclass
class Token:
    kind: str  # 'lparen', 'rparen', 'lbrack', 'rbrack', 'quote', 'str', 'char', 'atom', 'punct'
    value: str
    line: int


@dataclass
class Atom:
    value: str
    line: int
    kind: str = 'atom'  # 'atom', 'str', 'char', 'quote', 'punct'


@dataclass
class SexpList:
    items: list
    line: int
    kind: str = 'list'  # 'list', 'vec', 'quote'


def tokenize(text: str) -> list[Token]:
    """Tokenize Emacs Lisp source TEXT, skipping comments and tracking line numbers."""
    tokens: list[Token] = []
    i = 0
    n = len(text)
    line = 1
    while i < n:
        ch = text[i]
        if ch == '\n':
            line += 1
            i += 1
        elif ch in _WS:
            i += 1
        elif ch == ';':
            end = text.find('\n', i)
            i = n if end < 0 else end
        elif ch == '(':
            tokens.append(Token('lparen', '(', line))
            i += 1
        elif ch == ')':
            tokens.append(Token('rparen', ')', line))
            i += 1
        elif ch == '[':
            tokens.append(Token('lbrack', '[', line))
            i += 1
        elif ch == ']':
            tokens.append(Token('rbrack', ']', line))
            i += 1
        elif ch == '"':
            start_line = line
            start = i
            i += 1
            while i < n:
                c = text[i]
                if c == '\n':
                    line += 1
                    i += 1
                elif c == '\\' and i + 1 < n:
                    if text[i + 1] == '\n':
                        line += 1
                    i += 2
                elif c == '"':
                    i += 1
                    break
                else:
                    i += 1
            tokens.append(Token('str', text[start:i], start_line))
        elif ch == '?' and (i == 0 or text[i - 1] in ' \t\r\n\f([\'`,'):
            start_line = line
            start = i
            i += 2
            if i <= n and text[i - 1] == '\\':
                if i < n and text[i] in 'xuU':
                    while i < n and text[i] not in _DELIMS:
                        i += 1
                elif i < n:
                    if text[i] == '\n':
                        line += 1
                    i += 1
            tokens.append(Token('char', text[start:min(i, n)], start_line))
        elif ch in "'`,":
            if ch == ',' and i + 1 < n and text[i + 1] == '@':
                tokens.append(Token('quote', ',@', line))
                i += 2
            else:
                tokens.append(Token('quote', ch, line))
                i += 1
        elif ch == '#' and i + 1 < n and text[i + 1] == "'":
            tokens.append(Token('quote', "#'", line))
            i += 2
        elif ch == '@':
            tokens.append(Token('punct', '@', line))
            i += 1
        else:
            start = i
            start_line = line
            while i < n and text[i] not in _DELIMS:
                if text[i] == '\\' and i + 1 < n:
                    if text[i + 1] == '\n':
                        line += 1
                    i += 2
                else:
                    i += 1
            if i == start:
                tokens.append(Token('punct', text[i], start_line))
                i += 1
            else:
                tokens.append(Token('atom', text[start:i], start_line))
    return tokens


def symbol_tokens(source: str) -> Iterator[str]:
    """Yield Lisp symbol tokens from SOURCE, skipping comments, strings and chars."""
    for tok in tokenize(source):
        if tok.kind == 'atom':
            yield tok.value


def parse(source_or_tokens: str | list[Token]) -> list:
    """Parse Elisp SOURCE or token list into top-level Atom / SexpList nodes."""
    toks = tokenize(source_or_tokens) if isinstance(source_or_tokens, str) else source_or_tokens
    pos = 0
    n = len(toks)

    def parse_one():
        nonlocal pos
        if pos >= n:
            return None
        tok = toks[pos]
        if tok.kind == 'lparen':
            pos += 1
            items = []
            while pos < n and toks[pos].kind != 'rparen':
                item = parse_one()
                if item is not None:
                    items.append(item)
            if pos < n and toks[pos].kind == 'rparen':
                pos += 1
            return SexpList(items, tok.line, 'list')
        if tok.kind == 'lbrack':
            pos += 1
            items = []
            while pos < n and toks[pos].kind != 'rbrack':
                item = parse_one()
                if item is not None:
                    items.append(item)
            if pos < n and toks[pos].kind == 'rbrack':
                pos += 1
            return SexpList(items, tok.line, 'vec')
        if tok.kind == 'quote':
            pos += 1
            inner = parse_one()
            return SexpList([Atom(tok.value, tok.line, 'quote'), inner], tok.line, 'quote')
        if tok.kind in ('rparen', 'rbrack'):
            pos += 1
            return None
        pos += 1
        return Atom(tok.value, tok.line, tok.kind)

    forms = []
    while pos < n:
        form = parse_one()
        if form is not None:
            forms.append(form)
    return forms


def atom_name(node) -> str | None:
    """Return NODE's text if it is an Atom (excluding strings unless needed via .value)."""
    if isinstance(node, Atom):
        return node.value
    return None


def is_symbol(node, name: str | None = None) -> bool:
    """Return True when NODE is a non-string/non-char Atom (optionally matching NAME)."""
    if not isinstance(node, Atom) or node.kind != 'atom':
        return False
    return name is None or node.value == name


def is_list(node) -> bool:
    """Return True when NODE is a parenthesized SexpList."""
    return isinstance(node, SexpList) and node.kind == 'list'


def quoted_symbol(node) -> str | None:
    """Return symbol name if NODE is `'sym` or `(quote sym)`, else None."""
    if isinstance(node, SexpList) and len(node.items) == 2:
        head, target = node.items
        if node.kind == 'quote' and isinstance(head, Atom) and head.value == "'":
            if isinstance(target, Atom) and target.kind == 'atom':
                return target.value
        if node.kind == 'list' and is_symbol(head, 'quote'):
            if isinstance(target, Atom) and target.kind == 'atom':
                return target.value
    return None
