#!/usr/bin/env python3
"""Shared VCS binary detection avoiding jj / jjosh metadata corruption."""
from __future__ import annotations

from pathlib import Path
import shutil


def owner_binary(root: Path) -> str:
    """Return the Jujutsu binary (`jjosh` or `jj`) owning ROOT.

    `jjosh` keeps a private Git store at `.jj/repo/store/git`, whereas plain
    `jj` uses a colocated Git directory.  Running the wrong binary writes
    metadata the owning binary refuses to read, so callers must never mix them.
    """
    repository = Path(root) / ".jj" / "repo"
    # Secondary workspaces store a path to the owning repository in this file.
    if repository.is_file():
        target = Path(repository.read_text(encoding="utf-8").strip())
        repository = target if target.is_absolute() else (repository.parent / target).resolve()
    if repository.is_dir() and (repository / "store" / "git").is_dir():
        return "jjosh"
    return "jj"


def require_owner_binary(root: Path) -> str | None:
    """Return the owning Jujutsu binary for ROOT, or None outside `.jj` checkouts.

    Raises ValueError when `.jj` exists but the owning binary is not on PATH.
    """
    root = Path(root)
    if not (root / ".jj").is_dir():
        return None
    binary = owner_binary(root)
    if not shutil.which(binary):
        raise ValueError(f"{root}: {binary} is not on PATH; it owns this checkout")
    return binary
