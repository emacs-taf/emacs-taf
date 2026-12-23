"""Shared error model for ebook-parse.

Every failure carries one of the closed error codes and an executable hint so
the caller (an agent or the etaf-reader application) can act without guessing.
"""


class EbookError(Exception):
    """A classified failure with a stable code and an actionable hint."""

    def __init__(self, code, message, hint=""):
        super().__init__(message)
        self.code = code
        self.message = message
        self.hint = hint


ERROR_CODES = (
    "usage",
    "deps",
    "platform",
    "auth",
    "config",
    "notfound",
    "conflict",
    "blocked",
    "timeout",
    "external",
    "internal",
)


def not_found(path):
    return EbookError(
        "notfound",
        "文件不存在或不是普通文件: %s" % path,
        "检查路径；支持 .epub/.txt/.md/.markdown/.html/.htm/.fb2/.pdf",
    )


def unsupported(path):
    return EbookError(
        "usage",
        "不支持的格式: %s" % path,
        "支持 .epub/.txt/.md/.markdown/.html/.htm/.fb2/.pdf",
    )


def unreadable(path, reason):
    return EbookError(
        "external",
        "无法解析 %s: %s" % (path, reason),
        "确认文件完整且未加密；PDF 需要 poppler 的 pdftotext",
    )
