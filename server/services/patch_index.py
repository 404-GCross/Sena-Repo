from __future__ import annotations

import hashlib
import json
from contextlib import contextmanager
from pathlib import Path

from services.file_source import SourceUnavailable
from services.task_stop import checkpoint
from utils.process_lock import process_lock


def patch_identity(source_type: str, source_id: int | None, path: str) -> str:
    identity = f"{source_type or 'local'}|{source_id or ''}|{path}"
    digest = hashlib.sha1(identity.encode("utf-8")).hexdigest()[:16]
    return f"sp_{digest}"


def load_existing(json_path: Path) -> dict | None:
    try:
        raw = json_path.read_bytes()
    except FileNotFoundError:
        if json_path.is_symlink():
            raise SourceUnavailable('补丁索引链接无效，已保留原文件') from None
        return None
    return parse_index(raw)


def parse_index(raw: bytes) -> dict:
    try:
        data = json.loads(raw)
    except (ValueError, UnicodeError) as exc:
        raise SourceUnavailable("补丁索引无法解析，已保留原文件；请检查备份") from exc
    if (
        not isinstance(data, dict)
        or not isinstance(data.get("patches"), list)
        or any(
            not isinstance(p, dict)
            or not isinstance(p.get("file"), str)
            or not p["file"].strip()
            for p in data["patches"]
        )
    ):
        raise SourceUnavailable("补丁索引结构无效，已保留原文件；请检查备份")
    return data


@contextmanager
def patch_index_lock(path: Path):
    with process_lock(path.with_suffix(".write.lock"), blocking=False) as acquired:
        if not acquired:
            raise SourceUnavailable("补丁索引正在写入，请稍后重试")
        yield


def publish_scan_index(path: Path, data: dict, *, expected):
    with patch_index_lock(path):
        if load_existing(path) != expected:
            raise SourceUnavailable("扫描期间补丁索引已变化，已保留最新记录，请重试")
        write_index_locked(path, data)


def write_index_locked(path: Path, data: dict):
    import tempfile

    def replace(dest, payload):
        with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as handle:
            temp = Path(handle.name)
        try:
            temp.write_bytes(payload)
            checkpoint()
            temp.replace(dest)
        finally:
            temp.unlink(missing_ok=True)

    try:
        previous = path.read_bytes()
    except FileNotFoundError:
        previous = None
    if previous is not None:
        parse_index(previous)
        replace(path.with_suffix(".last-good.json"), previous)
    replace(path, json.dumps(data, ensure_ascii=False, indent=2).encode())


def merge(existing_patches: list[dict], scanned: list[dict]) -> list[dict]:
    """Keep user-filled fields from existing, add new files."""
    existing_by_file = {}
    for p in existing_patches:
        existing_by_file[p.get("file", "")] = p

    merged = []
    for s in scanned:
        old = existing_by_file.get(s["file"])
        if old:
            if not old.get("patch_id") and s.get("patch_id"):
                old["patch_id"] = s["patch_id"]
            if old.get("locked"):
                # Locked entries keep their metadata; only refresh facts about the file
                # itself so the list still shows the current size and source.
                for key in ("size", "display_file", "source_type", "source_id", "source_path", "analysis_mode"):
                    if s.get(key) is not None:
                        old[key] = s[key]
                merged.append(old)
                continue
            # Keep user's manual entries but update discovered fields
            if not old.get("app_id") and s.get("app_id"):
                old["app_id"] = s["app_id"]
            if not old.get("type") or old.get("type") == "misc":
                if s.get("type") and s["type"] != "misc":
                    old["type"] = s["type"]
            if not old.get("game_name") and s.get("game_name"):
                old["game_name"] = s["game_name"]
            if s.get("size") and not old.get("size"):
                old["size"] = s["size"]
            for key in ("source_type", "source_id", "source_path", "display_file", "analysis_mode"):
                if s.get(key) is not None:
                    old[key] = s[key]
            merged.append(old)
        else:
            merged.append(s)

    return merged
