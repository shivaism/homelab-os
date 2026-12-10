"""Shared rules and I/O helpers for photos-ingest, photos-index, and photos-review."""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import threading
from pathlib import Path
from typing import Callable, Iterable

MEDIA_EXTS = frozenset({
    ".jpg", ".jpeg", ".png", ".heic", ".heif", ".webp", ".gif", ".dng",
    ".mp4", ".mov", ".m4v", ".3gp", ".avi", ".wmv", ".mpg",
})
VIDEO_EXTS = frozenset({".mp4", ".mov", ".m4v", ".3gp", ".avi", ".wmv", ".mpg"})
DATE_TAGS = ("DateTimeOriginal", "CreateDate", "MediaCreateDate")
FOLDER_RE = re.compile(r"^(199\d|20\d{2})/(0[1-9]|1[0-2])\Z")
# WhatsApp: the date the file was saved or received, not taken.
WA_RE = re.compile(r"^(IMG|VID)-(\d{4})(\d{2})(\d{2})-WA\d+", re.IGNORECASE)
# WeChat: epoch milliseconds, when WeChat created the file.
WECHAT_RE = re.compile(r"^mmexport(\d{13})", re.IGNORECASE)


def is_media(name: str) -> bool:
    return os.path.splitext(name)[1].lower() in MEDIA_EXTS


def is_video(name: str) -> bool:
    return os.path.splitext(name)[1].lower() in VIDEO_EXTS


def is_messenger(name: str) -> bool:
    return bool(WA_RE.search(name) or WECHAT_RE.search(name))


def filing_month(meta: dict) -> str | None:
    """Return the first usable YYYY/MM date tag in DATE_TAGS order, or None."""
    for tag in DATE_TAGS:
        value = str(meta.get(tag) or "")
        if FOLDER_RE.match(value):
            return value
    return None


def is_trusted(name: str, meta: dict) -> bool:
    """True if photos-ingest will file this file without manual review."""
    if is_messenger(name):
        return False
    return filing_month(meta) is not None


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def atomic_write_text(path: Path, text: str) -> None:
    """Write text to a sibling temp file, fsync it, and replace path atomically."""
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
    try:
        with tmp.open("w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except OSError:
        tmp.unlink(missing_ok=True)
        raise


def read_exif_one(path: Path, extra_tags: Iterable[str] = (), timeout: int = 60) -> dict:
    """Read date tags (and optional extra tags) for a single file via ExifTool."""
    cmd = [
        "exiftool", "-config", "", "-j", "-d", "%Y/%m",
        *[f"-{t}" for t in DATE_TAGS],
        *[f"-{t}" for t in extra_tags],
        str(path),
    ]
    try:
        out = subprocess.run(
            cmd,
            capture_output=True,
            encoding="utf-8",
            errors="surrogateescape",
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return {}
    try:
        data = json.loads(out.stdout)
        return data[0] if isinstance(data, list) and data and isinstance(data[0], dict) else {}
    except (ValueError, IndexError):
        return {}


def read_exif_batch(
    paths: list[Path],
    extra_tags: Iterable[str] = (),
    chunk_size: int = 200,
    timeout: int = 120,
) -> dict[Path, dict]:
    """Read ExifTool tags for many files in chunks.

    ExifTool exits 1 if a single file in a chunk is corrupt while still printing valid JSON
    for the rest of the chunk. We parse whatever JSON stdout returned and only fall back to
    single-file calls for paths missing from the parsed output.
    """
    results: dict[Path, dict] = {}
    extra = list(extra_tags)
    for i in range(0, len(paths), chunk_size):
        chunk = paths[i : i + chunk_size]
        if not chunk:
            continue
        by_str = {str(p): p for p in chunk}
        cmd = [
            "exiftool", "-config", "", "-j", "-d", "%Y/%m",
            *[f"-{t}" for t in DATE_TAGS],
            *[f"-{t}" for t in extra],
            *by_str.keys(),
        ]
        parsed: dict[Path, dict] = {}
        try:
            out = subprocess.run(
                cmd,
                capture_output=True,
                encoding="utf-8",
                errors="surrogateescape",
                timeout=timeout,
            )
            if out.stdout.strip():
                rows = json.loads(out.stdout)
                if isinstance(rows, list):
                    for row in rows:
                        if not isinstance(row, dict):
                            continue
                        src = row.get("SourceFile")
                        if src in by_str:
                            parsed[by_str[src]] = row
        except (subprocess.TimeoutExpired, ValueError):
            parsed = {}
        results.update(parsed)
        for p in chunk:
            if p not in parsed:
                results[p] = read_exif_one(p, extra_tags=extra)
    return results


def read_review(
    review_path: Path,
    log_bad: Callable[[str], None] | None = None,
) -> dict[str, tuple[str, str]]:
    """Read .review JSONL into {reviewed_sha: (orig_sha, name)} (last entry wins)."""
    entries: dict[str, tuple[str, str]] = {}
    if not review_path.exists():
        return entries
    for line in review_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if not line.strip():
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            if log_bad:
                log_bad(line[:100])
            continue
        if not isinstance(entry, dict):
            if log_bad:
                log_bad(line[:100])
            continue
        rev = entry.get("reviewed")
        orig = entry.get("orig")
        name = entry.get("name", "")
        if isinstance(rev, str) and isinstance(orig, str) and rev and orig:
            entries[rev] = (orig, name if isinstance(name, str) else "")
    return entries


def read_manifest(
    manifest_path: Path,
    log_bad: Callable[[str], None] | None = None,
) -> tuple[dict[str, list[str]], dict[str, str]]:
    """Read manifest JSONL into (copies[orig]=[rel, ...], archived_sha[rel]=sha).

    All recorded archive paths per orig hash are kept in chronological order so append-only
    replacements after Samba deletes/edits take precedence over stale earlier entries. When
    a newer line reuses an existing archive path for a different orig hash, the path is
    detached from the previous owner so it cannot be treated as a duplicate of the old file.
    """
    copies: dict[str, list[str]] = {}
    archived_sha: dict[str, str] = {}
    owner: dict[str, str] = {}
    if not manifest_path.exists():
        return copies, archived_sha
    for line in manifest_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if not line.strip():
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            if log_bad:
                log_bad(line[:100])
            continue
        if not isinstance(entry, dict):
            if log_bad:
                log_bad(line[:100])
            continue
        orig = entry.get("orig")
        rel = entry.get("rel")
        sha = entry.get("sha") or ""
        if isinstance(orig, str) and isinstance(rel, str) and orig and rel:
            prev_orig = owner.get(rel)
            if prev_orig is not None and prev_orig != orig:
                prev_rels = copies.get(prev_orig)
                if prev_rels and rel in prev_rels:
                    prev_rels.remove(rel)
                    if not prev_rels:
                        del copies[prev_orig]
            owner[rel] = orig
            rels = copies.setdefault(orig, [])
            if rel in rels:
                rels.remove(rel)
            rels.append(rel)
            archived_sha[rel] = sha if isinstance(sha, str) else ""
    return copies, archived_sha
