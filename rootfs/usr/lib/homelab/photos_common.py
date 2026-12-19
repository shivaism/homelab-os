"""Shared rules and I/O helpers for photos-ingest, photos-index, and photos-review."""

from __future__ import annotations

import ctypes
import errno
import hashlib
import json
import os
import re
import shutil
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


NAME_MAX = 255
_AT_FDCWD = -100
_RENAME_NOREPLACE = 1

try:
    _libc = ctypes.CDLL(None, use_errno=True)
    _renameat2 = getattr(_libc, "renameat2", None)
    if _renameat2 is not None:
        _renameat2.argtypes = [
            ctypes.c_int,
            ctypes.c_char_p,
            ctypes.c_int,
            ctypes.c_char_p,
            ctypes.c_uint,
        ]
        _renameat2.restype = ctypes.c_int
except OSError:
    _renameat2 = None


def _truncate_stem_bytes(stem: str, max_bytes: int, fallback: str) -> str:
    if len(os.fsencode(stem)) <= max_bytes:
        return stem
    hi = min(len(stem), max_bytes)
    while hi > 0 and len(os.fsencode(stem[:hi])) > max_bytes:
        hi -= 1
    return stem[:hi] if hi > 0 else fallback


def unique_dest(directory: Path, name: str, digest: str) -> Path:
    """Return a non-existing path in directory, truncating stem bytes if needed for NAME_MAX."""
    if len(os.fsencode(name)) <= NAME_MAX:
        dest = directory / name
        if not os.path.lexists(dest):
            return dest
    stem, ext = os.path.splitext(name)
    ext_bytes = len(os.fsencode(ext))
    if ext_bytes > 32:
        stem, ext, ext_bytes = name, "", 0
    suffix_base = f"_{digest[:8]}"
    max_stem = max(1, NAME_MAX - len(suffix_base) - ext_bytes - 10)
    short_stem = _truncate_stem_bytes(stem, max_stem, digest[:8])
    dest = directory / f"{short_stem}{suffix_base}{ext}"
    n = 1
    while os.path.lexists(dest):
        dest = directory / f"{short_stem}{suffix_base}_{n}{ext}"
        n += 1
    return dest


def safe_move_no_clobber(src: Path, dest: Path) -> bool:
    """Move src to dest without overwriting an existing dest."""
    if os.path.lexists(dest):
        return False
    if _renameat2 is not None:
        rc = _renameat2(
            _AT_FDCWD,
            os.fsencode(src),
            _AT_FDCWD,
            os.fsencode(dest),
            _RENAME_NOREPLACE,
        )
        if rc == 0:
            return True
        if ctypes.get_errno() == errno.EEXIST:
            return False
    try:
        os.link(src, dest)
    except FileExistsError:
        return False
    except OSError:
        # Cross-device or fs.protected_hardlinks fallback: short-hash temp copy + atomic link.
        tag = hashlib.sha256(os.fsencode(dest.name)).hexdigest()[:12]
        tmp = dest.parent / f".mv.{os.getpid()}.{tag}"
        try:
            shutil.copy2(src, tmp)
            os.chmod(tmp, (tmp.stat().st_mode & 0o777) | 0o660)
            if os.path.lexists(dest):
                tmp.unlink(missing_ok=True)
                return False
            os.link(tmp, dest)
            tmp.unlink(missing_ok=True)
            src.unlink()
            return True
        except OSError:
            tmp.unlink(missing_ok=True)
            return False
    try:
        src.unlink()
    except OSError:
        dest.unlink(missing_ok=True)
        return False
    return True


def file_into_archive(
    f: Path,
    sha: str,
    orig: str,
    month: str | None,
    *,
    root: Path,
    outbox: Path,
    manifest: Path,
    copies: dict[str, list[str]],
    archived_sha: dict[str, str],
    log: Callable[[str], None],
    dry_run: bool = False,
    dupe_only: bool = False,
) -> tuple[str, str, list[str]]:
    """File one inbox file. The caller must hold .ingest.lock.

    sha is the file's hash now, orig the hash it arrived with (they differ once
    photos-review has written a date), month its YYYY/MM folder. A file whose orig
    matches an unchanged archived copy is removed as a duplicate. Otherwise it is moved
    into root/month without overwriting anything, recorded in the manifest, and copied
    into the outbox. dupe_only files are only ever removed as duplicates, never filed.
    copies and archived_sha (from read_manifest) are updated in place, so a second
    identical file in the same run is caught as a duplicate.

    Returns (outcome, detail, problems): outcome is "duplicate", "added" or "held";
    detail is the archive path, or why the file was held; problems lists manifest or
    outbox failures after the file was filed.
    """
    name = f.name
    matched_rel: str | None = None
    mismatched_rel: str | None = None
    for rel in reversed(copies.get(orig, ())):
        if not (root / rel).is_file():
            continue
        recorded = archived_sha.get(rel, "")
        try:
            current_archived = sha256(root / rel) if recorded else ""
        except OSError:
            current_archived = ""
        if recorded and recorded == current_archived:
            matched_rel = rel
            break
        if mismatched_rel is None:
            mismatched_rel = rel

    if matched_rel is not None:
        log(f"duplicate, removing from inbox: {name} (already at {matched_rel})")
        if dry_run:
            log(f"dry-run: rm -f {f}")
        else:
            f.unlink(missing_ok=True)
        return "duplicate", matched_rel, []
    if mismatched_rel is not None:
        log(
            f"the archived copy at {mismatched_rel} no longer matches "
            "the manifest; keeping the inbox copy"
        )
        copies.pop(orig, None)

    def held(why: str) -> tuple[str, str, list[str]]:
        log(f"{why}: {name}")
        return "held", why, []

    if dupe_only:
        return held("needs a date (open photos-review)")
    if not month:
        return held("no usable capture date, held")

    dest_dir = root / month
    dest = unique_dest(dest_dir, name, sha)
    rel_dest = str(dest.relative_to(root))

    if dry_run:
        log(f"dry-run: mkdir -p {dest_dir}")
        log(f"dry-run: mv -n {f} {dest}")
        log(f"would add: {name} -> {rel_dest}")
        return "added", rel_dest, []

    try:
        dest_dir.mkdir(parents=True, exist_ok=True)
    except OSError:
        return held(f"could not create {month}, left in inbox")

    if not safe_move_no_clobber(f, dest) or f.exists() or not dest.is_file():
        return held("could not move, left in inbox")

    problems: list[str] = []
    try:
        with manifest.open("a", encoding="utf-8") as mfh:
            mfh.write(json.dumps({"orig": orig, "sha": sha, "rel": rel_dest}) + "\n")
            mfh.flush()
    except OSError:
        problems.append(f"could not record in the manifest: {name}")
        log(problems[-1])

    rels = copies.setdefault(orig, [])
    if rel_dest in rels:
        rels.remove(rel_dest)
    rels.append(rel_dest)
    archived_sha[rel_dest] = sha

    out = unique_dest(outbox, dest.name, sha)
    tmp = outbox / f".cp.{os.getpid()}.{sha[:12]}"
    try:
        shutil.copy2(dest, tmp)
        os.replace(tmp, out)
    except OSError:
        problems.append(f"could not copy into outbox: {name}")
        log(problems[-1])
        tmp.unlink(missing_ok=True)

    log(f"added: {name} -> {rel_dest}")
    return "added", rel_dest, problems
