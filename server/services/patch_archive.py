from __future__ import annotations

import asyncio
import re
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path

from fastapi import HTTPException
from models.file_source import FileSource
from services.file_source import (
    adapter_from_source,
)
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

_MAX_TREE_ENTRIES = 2500
_MAX_OPENLIST_TREE_SCAN_BYTES = 2 * 1024 * 1024 * 1024


def _is_relative_safe_archive_path(path: str) -> bool:
    cleaned = path.replace("\\", "/").strip()
    if not cleaned or cleaned.startswith("/"):
        return False
    if re.match(r"^[A-Za-z]:", cleaned):
        return False
    return ".." not in [part for part in cleaned.split("/") if part]


def _safe_archive_member_path(path: str) -> str:
    cleaned = path.replace("\\", "/").strip()
    while cleaned.startswith("./"):
        cleaned = cleaned[2:]
    return cleaned.rstrip("/") if cleaned != "/" else ""


def seven_zip_executable() -> str | None:
    for name in ("7zz", "7z", "7za"):
        exe = shutil.which(name)
        if exe:
            return exe
    return None


def parse_7z_slt(output: str, archive_path: Path) -> tuple[list[dict], list[dict]]:
    raw_entries: list[dict] = []
    current: dict[str, str] = {}

    def flush():
        if not current:
            return
        path = _safe_archive_member_path(current.get("Path", ""))
        if not path or path == str(archive_path):
            current.clear()
            return
        size_text = current.get("Size", "0")
        try:
            size = int(size_text) if size_text else 0
        except ValueError:
            size = 0
        attributes = current.get("Attributes", "").partition(" ")[0]
        is_dir = current.get("Folder") == "+" or "D" in attributes or current.get("Path", "").endswith("/")
        raw_entries.append({"path": path, "type": "dir" if is_dir else "file", "size": size})
        current.clear()

    for line in output.splitlines():
        if not line.strip():
            flush()
            continue
        if " = " not in line:
            continue
        key, value = line.split(" = ", 1)
        current[key] = value
    flush()
    return _build_archive_tree(raw_entries)


def list_zip_entries(archive_path: Path) -> tuple[list[dict], list[dict]]:
    raw_entries = []
    with zipfile.ZipFile(archive_path) as zf:
        for info in zf.infolist():
            path = _safe_archive_member_path(info.filename)
            if not path:
                continue
            raw_entries.append({
                "path": path,
                "type": "dir" if info.is_dir() else "file",
                "size": 0 if info.is_dir() else info.file_size,
            })
    return _build_archive_tree(raw_entries)


def list_archive_entries(archive_path: Path) -> dict:
    tree: list[dict]
    risks: list[dict]
    exe = seven_zip_executable()
    if exe:
        proc = subprocess.run(
            [exe, "l", "-slt", "-p-", str(archive_path)],
            capture_output=True,
            text=True,
            timeout=120,
            check=False,
        )
        if proc.returncode != 0:
            message = (proc.stderr or proc.stdout or "Archive listing failed").strip()
            raise HTTPException(status_code=422, detail=message[-500:])
        tree, risks = parse_7z_slt(proc.stdout, archive_path)
    elif archive_path.suffix.lower() == ".zip":
        tree, risks = list_zip_entries(archive_path)
    else:
        raise HTTPException(status_code=501, detail="Server archive listing tool is not installed")

    file_count = sum(1 for item in tree if item["type"] == "file")
    dir_count = sum(1 for item in tree if item["type"] == "dir")
    total_size = sum(int(item.get("size") or 0) for item in tree if item["type"] == "file")
    top_dirs = {
        item["path"].split("/", 1)[0]
        for item in tree
        if item["path"] and "/" in item["path"]
    }
    top_files = [
        item
        for item in tree
        if item["type"] == "file" and "/" not in item["path"]
    ]
    recommended_patch_dir = ""
    if len(top_dirs) == 1 and not top_files:
        recommended_patch_dir = next(iter(top_dirs))
        risks.append({
            "level": "warning",
            "code": "single_outer_dir",
            "message": f"检测到单一外层目录 {recommended_patch_dir}，建议作为补丁源目录。",
        })
    if len(tree) >= _MAX_TREE_ENTRIES:
        risks.append({
            "level": "warning",
            "code": "tree_truncated",
            "message": f"目录树仅返回前 {_MAX_TREE_ENTRIES} 项。",
        })
    return {
        "archive_type": archive_path.suffix.lower().lstrip("."),
        "file_count": file_count,
        "dir_count": dir_count,
        "total_uncompressed_size": total_size,
        "recommended": {
            "patch_dir": recommended_patch_dir,
            "target_dir": "",
        },
        "risks": risks,
        "tree": tree[:_MAX_TREE_ENTRIES],
        "truncated": len(tree) > _MAX_TREE_ENTRIES,
    }


def _build_archive_tree(raw_entries: list[dict]) -> tuple[list[dict], list[dict]]:
    nodes: dict[str, dict] = {}
    risks: list[dict] = []
    invalid_count = 0
    for entry in raw_entries:
        path = _safe_archive_member_path(entry.get("path", ""))
        if not _is_relative_safe_archive_path(path):
            invalid_count += 1
            continue
        parts = [part for part in path.split("/") if part]
        for index in range(1, len(parts)):
            dir_path = "/".join(parts[:index])
            nodes.setdefault(
                dir_path,
                {"path": dir_path, "name": parts[index - 1], "type": "dir", "size": 0, "depth": index - 1},
            )
        is_dir = entry.get("type") == "dir"
        nodes[path] = {
            "path": path,
            "name": parts[-1] if parts else path,
            "type": "dir" if is_dir else "file",
            "size": 0 if is_dir else int(entry.get("size") or 0),
            "depth": max(0, len(parts) - 1),
        }
    if invalid_count:
        risks.append({
            "level": "danger",
            "code": "unsafe_paths",
            "message": f"忽略 {invalid_count} 个不安全路径。",
        })
    tree = sorted(nodes.values(), key=lambda item: (item["path"].lower(), item["type"] != "dir"))
    return tree, risks


async def download_openlist_patch_to_temp(entry: dict, session: AsyncSession) -> Path:
    size = int(entry.get("size") or 0)
    if size > _MAX_OPENLIST_TREE_SCAN_BYTES:
        raise HTTPException(status_code=413, detail="Patch archive is too large for server-side tree scan")
    result = await session.execute(select(FileSource).where(FileSource.id == entry.get("source_id")))
    source = result.scalar_one_or_none()
    if source is None:
        raise HTTPException(status_code=404, detail="OpenList source not found")
    adapter = adapter_from_source(source, "openlist")
    raw_url = await asyncio.to_thread(adapter.download_url, entry.get("source_path") or entry.get("file", ""))
    suffix = Path(entry.get("source_path") or entry.get("file") or "patch").suffix
    fd, temp_name = tempfile.mkstemp(prefix="sena_patch_tree_", suffix=suffix)
    temp_path = Path(temp_name)
    bytes_read = 0
    try:
        import httpx
        with open(fd, "wb", closefd=True) as out:
            try:
                with httpx.stream("GET", raw_url, follow_redirects=True, timeout=httpx.Timeout(120.0, connect=15.0)) as resp:
                    if resp.status_code >= 400:
                        raise HTTPException(status_code=502, detail=f"OpenList download failed: {resp.status_code}")
                    for chunk in resp.iter_bytes(1024 * 1024):
                        if not chunk:
                            continue
                        bytes_read += len(chunk)
                        if bytes_read > _MAX_OPENLIST_TREE_SCAN_BYTES:
                            raise HTTPException(status_code=413, detail="Patch archive is too large for server-side tree scan")
                        out.write(chunk)
            except httpx.HTTPError as exc:
                raise HTTPException(status_code=502, detail="OpenList download request failed") from exc
    except Exception:
        temp_path.unlink(missing_ok=True)
        raise
    return temp_path


# Models
