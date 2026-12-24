"""Archive detection."""

from __future__ import annotations

from pathlib import Path

# Supported archive extensions
ARCHIVE_EXTENSIONS = {".rar", ".zip", ".7z", ".apk", ".ipa", ".tar", ".gz", ".xz", ".bz2"}


def is_archive(filepath: str | Path) -> bool:
    """Check if a file is a supported archive format."""
    return Path(filepath).suffix.lower() in ARCHIVE_EXTENSIONS
