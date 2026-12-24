from __future__ import annotations

import zipfile
import zlib
from pathlib import Path
from typing import Any

from services.backup import patch_rules
from services.backup.common import (
    ENTRY_SOURCES,
    KIND,
    MEDIA_KEY_RE,
    MEDIA_KINDS,
    SCHEMA_VERSION,
)
from utils import backup_limits
from utils.operation_error import fail


def read_backup_payload(path: Path) -> dict[str, Any]:
    if not path.is_file():
        fail(f"文件不存在: {path}", 3)
    try:
        data = backup_limits.load_backup_json(path)
    except backup_limits.BackupLimitError as exc:
        fail(str(exc), 3)
    except (OSError, ValueError, zipfile.BadZipFile, RuntimeError, RecursionError, zlib.error):
        fail("备份文件无法解析或已经损坏", 3)
    if not isinstance(data, dict):
        fail("备份文件顶层必须是对象", 3)
    if data.get("kind") != KIND:
        fail("备份文件类型不正确，不是 Sena-Repo 备份", 3)
    if data.get("schema_version") != SCHEMA_VERSION:
        fail(
            f"备份格式版本 {data.get('schema_version')} 已不再支持，"
            "请用当前版本的 senacli backup 重新导出",
            3,
        )
    return data


def _expect_list(value: Any, label: str) -> list[Any]:
    if not isinstance(value, list):
        fail(f"备份结构不正确: {label} 必须是数组", 3)
    return value


def _expect_dict(value: Any, label: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        fail(f"备份结构不正确: {label} 必须是对象", 3)
    return value


def _require(entry: dict[str, Any], key: str, label: str) -> Any:
    value = entry.get(key)
    if value in (None, ""):
        fail(f"备份结构不正确: {label} 缺少 {key}", 3)
    return value


def normalise_payload(data: dict[str, Any]) -> dict[str, Any]:
    """Validate the archive structure and cross-references before touching data."""
    library = _expect_dict(data.get("library") or {}, "library")
    accounts = _expect_dict(data.get("accounts") or {}, "accounts")
    settings = _expect_dict(data.get("settings") or {}, "settings")
    steam_patch = _expect_dict(data.get("steam_patch") or {}, "steam_patch")
    media_raw = _expect_dict(data.get("media") or {}, "media")

    sources = _expect_list(library.get("file_sources") or [], "library.file_sources")
    source_keys: set[str] = set()
    for entry in sources:
        entry = _expect_dict(entry, "library.file_sources[]")
        key = _require(entry, "key", "文件源")
        if key in source_keys:
            fail(f"备份结构不正确: 文件源标识 {key} 重复", 3)
        source_keys.add(key)

    roots = _expect_list(library.get("roots") or [], "library.roots")
    root_keys: set[str] = set()
    for entry in roots:
        entry = _expect_dict(entry, "library.roots[]")
        key = _require(entry, "key", "目录库")
        if key in root_keys:
            fail(f"备份结构不正确: 目录库标识 {key} 重复", 3)
        root_keys.add(key)
        if str(entry.get("source_type") or "local") == "openlist":
            source_key = entry.get("source_key")
            if not source_key or source_key not in source_keys:
                fail(
                    f"备份结构不正确: 目录库 {entry.get('path')} 引用了缺失的文件源",
                    3,
                )

    media: dict[str, dict[str, dict[str, Any]]] = {}
    for kind in MEDIA_KINDS:
        entries = _expect_list(media_raw.get(kind) or [], f"media.{kind}")
        known: dict[str, dict[str, Any]] = {}
        for entry in entries:
            entry = _expect_dict(entry, f"media.{kind}[]")
            key = _require(entry, "key", f"媒体 {kind}")
            if not MEDIA_KEY_RE.match(str(key)):
                fail(f"备份结构不正确: 媒体标识不合法: {key}", 3)
            if key in known:
                fail("备份结构不正确: 媒体标识重复", 3)
            known[key] = entry
        media[kind] = known

    games = _expect_list(library.get("games") or [], "library.games")
    game_keys: set[str] = set()
    for entry in games:
        entry = _expect_dict(entry, "library.games[]")
        key = _require(entry, "key", "游戏")
        if key in game_keys:
            fail(f"备份结构不正确: 游戏标识 {key} 重复", 3)
        game_keys.add(key)
        entry_source = str(entry.get("entry_source") or "library")
        if entry_source not in ENTRY_SOURCES:
            fail(f"备份结构不正确: 未知的条目标识 {entry_source}", 3)
        if entry_source == "library" and entry.get("root_key") not in root_keys:
            fail(f"备份结构不正确: 游戏 {entry.get('name')} 引用了缺失的目录库", 3)
        for field, kind in (("cover", "covers"), ("background", "backgrounds")):
            value = entry.get(field)
            if value and value not in media[kind]:
                fail(f"备份结构不正确: 游戏 {entry.get('name')} 的图片不在媒体清单中", 3)

    by_key = {game['key']: game for game in games}
    for entry in games:
        target_key = entry.get('merged_into_key')
        if target_key is not None:
            target = by_key.get(target_key) if isinstance(target_key, str) else None
            if not target or target is entry or target.get('merged_into_key') or entry.get('is_deleted') is not True:
                fail('备份结构不正确: 已归并条目的目标无效', 3)
    versions = _expect_list(library.get("versions") or [], "library.versions")
    for entry in versions:
        entry = _expect_dict(entry, "library.versions[]")
        if entry.get("game_key") not in game_keys:
            fail("备份结构不正确: 版本引用了缺失的游戏", 3)
        if by_key[entry['game_key']].get('merged_into_key'):
            fail('备份结构不正确: 版本应属于合并后的游戏', 3)
        if entry.get("source_key") and entry["source_key"] not in source_keys:
            fail("备份结构不正确: 版本引用了缺失的文件源", 3)

    for entry in _expect_list(library.get("game_tags") or [], "library.game_tags"):
        entry = _expect_dict(entry, "library.game_tags[]")
        if entry.get("game_key") not in game_keys:
            fail("备份结构不正确: 标签关联引用了缺失的游戏", 3)

    for entry in _expect_list(accounts.get("users") or [], "accounts.users"):
        entry = _expect_dict(entry, "accounts.users[]")
        _require(entry, "username", "账号")
        avatar = entry.get("avatar")
        if avatar and avatar not in media["avatars"]:
            fail(f"备份结构不正确: 账号 {entry.get('username')} 的头像不在媒体清单中", 3)
        raw_bindings = entry.get("oauth_bindings")
        if raw_bindings is not None:
            for binding in _expect_list(
                raw_bindings, "accounts.users[].oauth_bindings"
            ):
                binding = _expect_dict(
                    binding, "accounts.users[].oauth_bindings[]"
                )
                provider_key = str(binding.get("provider") or "").strip()
                if provider_key not in {"nextmoe", "hikarinagi"}:
                    fail(
                        f"备份结构不正确: 账号 {entry.get('username')} 的第三方提供方无效",
                        3,
                    )

    rules = _expect_list(steam_patch.get("rules") or [], "steam_patch.rules")
    for entry in rules:
        entry = _expect_dict(entry, "steam_patch.rules[]")
        if not isinstance(entry.get("identity"), dict) or not isinstance(entry.get("rule"), dict):
            fail("备份结构不正确: 补丁规则缺少 identity 或 rule", 3)

    patch_roots = _expect_list(steam_patch.get("roots") or [], "steam_patch.roots")
    for entry in patch_roots:
        entry = _expect_dict(entry, "steam_patch.roots[]")
        _require(entry, "path", "补丁库目录")
        source_key = entry.get("source_key")
        if str(entry.get("source_type") or "local") == "openlist":
            if not source_key or source_key not in source_keys:
                fail(f"备份结构不正确: 补丁库目录 {entry.get('path')} 引用了缺失的文件源", 3)

    return {
        "rules": rules,
        "keywords": patch_rules.normalise_keywords(steam_patch.get("keywords")),
        "patch_roots": patch_roots,
        "library": library,
        "settings": settings,
        "accounts": accounts,
        "media": media,
    }
