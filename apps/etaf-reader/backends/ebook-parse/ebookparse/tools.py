"""External process helpers with a bounded run time."""

import shutil
import subprocess

from .errors import EbookError

DEFAULT_TIMEOUT = 120


def which(name):
    """Return the path of NAME on PATH, or None."""
    return shutil.which(name)


def run(command, timeout=DEFAULT_TIMEOUT, stdin=None):
    """Run COMMAND and return (stdout, stderr); classify failures."""
    if timeout is None or timeout <= 0:
        timeout = DEFAULT_TIMEOUT
    try:
        result = subprocess.run(
            command,
            input=stdin,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
            check=False,
        )
    except FileNotFoundError:
        binary = command[0] if command else "?"
        raise EbookError(
            "deps",
            "找不到外部程序 %s" % binary,
            "macOS: brew install poppler；Linux: apt install poppler-utils",
        )
    except subprocess.TimeoutExpired:
        raise EbookError(
            "timeout",
            "%s 超过 %ss 未完成" % (command[0], timeout),
            "重试或加大 --timeout",
        )
    if result.returncode != 0:
        detail = (result.stderr or b"").decode("utf-8", "replace").strip()
        raise EbookError(
            "external",
            "%s 失败（退出码 %s）：%s" % (command[0], result.returncode,
                                        detail[:400] or "无输出"),
            "确认文件未损坏；PDF 需要 poppler 的 %s" % command[0],
        )
    return result.stdout, result.stderr
