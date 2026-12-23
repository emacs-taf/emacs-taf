"""Writing embedded assets (images) to the extract directory."""

import hashlib
import os
import re

MAGIC = ((b"\x89PNG\r\n\x1a\n", ".png"),
         (b"\xff\xd8\xff", ".jpg"),
         (b"GIF87a", ".gif"),
         (b"GIF89a", ".gif"),
         (b"RIFF", ".webp"),
         (b"BM", ".bmp"))


def image_extension(data, source):
    """Return the image extension for DATA, falling back to SOURCE."""
    for magic, extension in MAGIC:
        if data.startswith(magic):
            return extension
    head = data[:256].lstrip()
    if head.startswith(b"<svg") or head.startswith(b"<?xml"):
        return ".svg"
    extension = os.path.splitext(source)[1].lower()
    return extension if extension in (".png", ".jpg", ".jpeg", ".gif",
                                      ".webp", ".bmp", ".svg") else ".bin"


def safe_stem(source):
    stem = os.path.splitext(os.path.basename(source))[0]
    stem = re.sub(r"[^A-Za-z0-9._-]+", "-", stem).strip("-")
    return stem or "image"


def write_asset(data, source, media_dir, prefix, name=None):
    """Write DATA under MEDIA_DIR and return PREFIX + file name.

    The content hash keeps same-named images from different chapters apart and
    makes repeated extraction idempotent.
    """
    extension = image_extension(data, source)
    digest = hashlib.sha1(data).hexdigest()[:10]
    if name:
        file_name = "%s-%s%s" % (name, digest, extension)
    else:
        file_name = "%s-%s%s" % (safe_stem(source), digest, extension)
    os.makedirs(media_dir, exist_ok=True)
    target = os.path.join(media_dir, file_name)
    if not os.path.isfile(target):
        with open(target, "wb") as handle:
            handle.write(data)
    return prefix + file_name
