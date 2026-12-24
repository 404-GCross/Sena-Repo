from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import zipfile
from collections import Counter
from pathlib import Path
from typing import Any

import database as db
from services.backup import patch_rules
from sqlalchemy import select, text
from sqlalchemy.orm import selectinload
from utils.operation_error import fail

from models.file_source import FileSource, SteamPatchRoot
from models.game import (
    Company,
    Game,
    GameTag,
    GameVersion,
    PlatformCategory,
)
from models.ignore_list import IgnoreList
from models.root_directory import RootDirectory
from models.tag import Tag
from models.user import User, UserOAuthBinding
from services.backup.common import (
    EXPORT_SCOPES,
    JSON_NAME,
    KIND,
    MEDIA_KINDS,
    SCHEMA_VERSION,
    SCOPE_ALL,
    SCOPE_LIBRARY,
    SCOPE_PATCH,
    _basename,
    _iso,
    media_dirs,
    staged_backup,
    utc_iso,
)
from services.backup.validation import normalise_payload, read_backup_payload
from services.platforms import SYSTEM_CATEGORY_NAME
from utils import backup_limits
from utils.secrets import (
    SCRAPER_SECRET_KEYS,
    decrypt_secret,
)


logger = logging.getLogger(__name__)


async def _export_file_sources(session, source_keys: dict[int, str], *, only_selected=False) -> list[dict]:
    query = select(FileSource).order_by(FileSource.id)
    if only_selected:
        query = query.where(FileSource.id.in_(source_keys))
    rows = await session.scalars(query)
    return [
        {
            "key": source_keys[source.id],
            "name": source.name,
            "type": source.type,
            "base_url": source.base_url,
            "username": source.username,
            "password": _safe_decrypt(source.password),
            "enabled": bool(source.enabled),
        }
        for source in rows
    ]


async def _export_library(session, source_keys: dict[int, str] | None = None) -> dict[str, list[dict[str, Any]]]:
    if source_keys is None:
        ids = await session.scalars(select(FileSource.id))
        source_keys = {source_id: f"src-{source_id}" for source_id in ids}
    company_rows = (await session.scalars(select(Company).order_by(Company.id))).all()
    companies = {c.id: c.name for c in company_rows}
    root_rows = list(
        (await session.execute(select(RootDirectory).order_by(RootDirectory.id))).scalars()
    )
    root_keys = {root.id: f"root-{index}" for index, root in enumerate(root_rows, 1)}
    games = list((await session.execute(select(Game).order_by(Game.id))).scalars())
    game_keys = {game.id: f"game-{index}" for index, game in enumerate(games, 1)}
    versions = list(
        (await session.execute(select(GameVersion).order_by(GameVersion.id))).scalars()
    )
    tags = (await session.scalars(select(Tag).order_by(Tag.id))).all()
    game_tags = (await session.scalars(select(GameTag).order_by(GameTag.id))).all()
    ignored = (await session.scalars(select(IgnoreList).order_by(IgnoreList.id))).all()

    tag_names = {t.id: t.name for t in tags}
    root_paths = {r.id: r.path for r in root_rows}

    return {
        "file_sources": await _export_file_sources(session, source_keys),
        "roots": [
            {
                "key": root_keys[root.id],
                "path": root.path,
                "source_type": root.source_type,
                "source_key": source_keys.get(root.source_id),
                "source_name": root.source_name,
                "source_path": root.source_path,
                "enable_batch_scrape": bool(root.enable_batch_scrape),
            }
            for root in root_rows
        ],
        "companies": [
            {"name": c.name, "created_at": _iso(c.created_at)} for c in company_rows
        ],
        "games": [
            {
                "key": game_keys[game.id],
                "name": game.name,
                "company": companies.get(game.company_id),
                "root_key": root_keys.get(game.root_id),
                "root": root_paths.get(game.root_id),
                "folder_path": game.folder_path,
                "merged_into_key": game_keys.get(game.merged_into_id),
                "entry_source": game.entry_source,
                "cover": _basename(game.cover_path),
                "background": _basename(game.bg_path),
                "is_nsfw": bool(game.is_nsfw),
                "nsfw_manual": bool(game.nsfw_manual),
                "nsfw_image_checked": bool(game.nsfw_image_checked),
                "developer": game.developer,
                "alias": game.alias,
                "description": game.description,
                "release_date": game.release_date,
                "vndb_id": game.vndb_id,
                "steam_id": game.steam_id,
                "bangumi_id": game.bangumi_id,
                "hikarinagi_id": game.hikarinagi_id,
                "nextmoe_id": game.nextmoe_id,
                "length": game.length or 0,
                "length_minutes": game.length_minutes or 0,
                "metadata_locked": bool(game.metadata_locked),
                "name_locked": bool(game.name_locked),
                "is_deleted": bool(game.is_deleted),
                "imported_at": _iso(game.imported_at),
                "updated_at": _iso(game.updated_at),
            }
            for game in games
        ],
        "versions": [
            {
                "game_key": game_keys.get(version.game_id),
                "game": None,
                "platform": version.platform or SYSTEM_CATEGORY_NAME,
                "platform_is_fallback": bool(version.platform_is_fallback),
                "filename": version.filename,
                "file_path": version.file_path,
                "source_type": version.source_type,
                "source_key": source_keys.get(version.source_id),
                "source_path": version.source_path,
                "file_size": version.file_size or 0,
                "extract_password": version.extract_password,
                "checksum_algo": version.checksum_algo,
                "source_revision": version.source_revision,
                "checksum": version.checksum,
                "checksum_updated_at": _iso(version.checksum_updated_at),
            }
            for version in versions
        ],
        "tags": [{"name": tag.name, "color": tag.color} for tag in tags],
        "game_tags": [
            {
                "game_key": game_keys.get(row.game_id),
                "tag": tag_names.get(row.tag_id),
                "source": row.source,
                "weight": row.weight or 0.0,
                "is_spoiler": bool(row.is_spoiler),
            }
            for row in game_tags
        ],
        "ignore_list": [
            {"path": item.path, "deleted_at": _iso(item.deleted_at)} for item in ignored
        ],
    }


async def _export_platform_categories(session) -> list[dict[str, Any]]:
    result = await session.execute(
        select(PlatformCategory)
        .options(selectinload(PlatformCategory.rules))
        .order_by(
            PlatformCategory.sort_order,
            PlatformCategory.id,
        )
    )
    return [
        {
            "name": category.name,
            "sort_order": category.sort_order,
            "is_system": bool(category.is_system),
            "rules": [
                {
                    "kind": rule.kind,
                    "pattern": rule.pattern,
                    "sort_order": rule.sort_order,
                }
                for rule in sorted(
                    category.rules, key=lambda item: (item.sort_order, item.id)
                )
            ],
        }
        for category in result.scalars().all()
    ]


async def _export_steam_patch(session, config, source_keys: dict[int, str]) -> dict[str, Any]:
    steam_patch: dict[str, Any] = {"rules": [], "roots": []}

    index_path = patch_rules.patch_index_path(config)
    if index_path.is_file():
        index_data = patch_rules.load_patch_index(index_path)
        steam_patch["rules"] = patch_rules.rule_entries(index_data["patches"], source_keys)
    keywords, _ = patch_rules.read_keywords(patch_rules.keywords_path(config))
    if keywords:
        steam_patch["keywords"] = keywords

    roots = list(
        (await session.execute(select(SteamPatchRoot).order_by(SteamPatchRoot.id))).scalars()
    )
    steam_patch["roots"] = [
        {
            "path": root.path,
            "source_type": root.source_type,
            "source_key": source_keys.get(root.source_id) if root.source_type == "openlist" else None,
            "source_name": root.source_name,
            "analysis_mode": root.analysis_mode,
        }
        for root in roots
    ]
    return steam_patch


async def _export_accounts(session) -> dict[str, list[dict[str, Any]]]:
    users = list((await session.execute(select(User).order_by(User.id))).scalars())
    binding_rows = list(
        (await session.execute(select(UserOAuthBinding).order_by(UserOAuthBinding.id))).scalars()
    )
    bindings_by_user: dict[int, list[UserOAuthBinding]] = {}
    for binding in binding_rows:
        bindings_by_user.setdefault(binding.user_id, []).append(binding)
    return {
        "users": [
            {
                "username": user.username,
                "password_hash": user.password_hash,
                "salt": user.salt,
                "role": user.role,
                "is_admin": bool(user.is_admin),
                "status": user.status,
                "avatar": _basename(user.avatar_path),
                "created_at": _iso(user.created_at),
                "oauth_provider": user.oauth_provider,
                "oauth_subject": user.oauth_subject,
                "oauth_name": user.oauth_name,
                "oauth_user_id": user.oauth_user_id,
                "oauth_bindings": [
                    {
                        "provider": binding.provider,
                        "subject": binding.subject,
                        "name": binding.name,
                        "user_id": binding.oauth_user_id,
                    }
                    for binding in bindings_by_user.get(user.id, [])
                ],
                "password_set": bool(user.password_set),
            }
            for user in users
        ]
    }


def _safe_decrypt(value: str | None) -> str:
    """Decrypt a stored credential; a broken value is exported as empty text."""
    try:
        return decrypt_secret(value)
    except Exception:
        logger.warning("警告: 有一项凭据无法解密，导出结果中该字段为空")
        return ""


def _export_settings(config) -> dict[str, Any]:
    """Collect persisted app settings (scan + scraper, credentials decrypted)."""
    settings: dict[str, Any] = {}
    data_dir = Path(config.data_path)
    scan_path = data_dir / "scan_settings.json"
    if scan_path.is_file():
        try:
            settings["scan"] = json.loads(scan_path.read_text(encoding="utf-8"))
        except Exception:
            logger.warning("警告: 扫描设置无法读取，已跳过")
    scraper_path = data_dir / "scraper_config.json"
    if scraper_path.is_file():
        try:
            data = json.loads(scraper_path.read_text(encoding="utf-8"))
        except Exception:
            data = {}
        if isinstance(data, dict) and data:
            for key in SCRAPER_SECRET_KEYS:
                value = data.get(key)
                if isinstance(value, str) and value:
                    data[key] = _safe_decrypt(value)
            settings["scraper"] = data
    custom_regex = getattr(config, "custom_regex", None) or []
    if custom_regex:
        settings["custom_regex"] = [
            {
                "pattern": item.pattern,
                "platform": item.platform,
                "description": item.description,
            }
            for item in custom_regex
        ]
    return settings


async def build_payload(config, scope: str = SCOPE_ALL) -> dict[str, Any]:
    """Collect the backup payload; `scope` limits it to patch rules or the library."""
    if scope not in EXPORT_SCOPES:
        raise ValueError(f"unknown backup scope: {scope}")

    payload: dict[str, Any] = {
        "kind": KIND,
        "schema_version": SCHEMA_VERSION,
        "app": "Sena-Repo",
        "exported_at": utc_iso(),
        "source": {
            "data_path": str(config.data_path),
            "patch_index": str(patch_rules.patch_index_path(config)),
            "keywords": str(patch_rules.keywords_path(config)),
        },
        "scope": scope,
        "steam_patch": {},
        "library": {},
        "accounts": {},
        "settings": {},
        "media": {kind: [] for kind in MEDIA_KINDS},
    }

    async with db._session_factory() as session:
        await session.execute(text("BEGIN"))
        source_rows = (await session.execute(select(FileSource.id, FileSource.name))).all()
        source_keys = {source_id: f"src-{source_id}" for source_id, _ in source_rows}
        if scope in (SCOPE_ALL, SCOPE_PATCH):
            payload["steam_patch"] = await _export_steam_patch(session, config, source_keys)
        if scope in (SCOPE_ALL, SCOPE_LIBRARY):
            library = await _export_library(session, source_keys)
            library["platform_categories"] = await _export_platform_categories(session)
            payload["accounts"] = await _export_accounts(session)
            payload["settings"] = _export_settings(config)
            from models.agent import AgentConfig
            agent = await session.get(AgentConfig, 1)
            if agent is not None:
                payload["settings"]["agent"] = {
                    **{k: v for k, v in agent.settings.items() if k not in {"api_key", "proxy_password", "proxy_username"}},
                    "enabled": False,
                    "api_key": "",
                    "proxy_password": "",
                    "proxy_username": "",
                }
        else:
            steam_patch = payload["steam_patch"]
            used_keys = {root["source_key"] for root in steam_patch["roots"]}
            used_keys.update(rule["identity"]["source_key"] for rule in steam_patch["rules"])
            selected = {source_id: key for source_id, key in source_keys.items() if key in used_keys}
            sources = await _export_file_sources(session, selected, only_selected=True)
            name_counts = Counter(name for _, name in source_rows)
            for source in sources:
                if name_counts[source["name"]] > 1:
                    # A same-name sibling may have been omitted from this patch-only archive.
                    source["match_by_address"] = True
            library = {"file_sources": sources}
        payload["library"] = library

    return payload


def _media_key(handle, suffix: str) -> str:
    digest = hashlib.sha256()
    for chunk in iter(lambda: handle.read(1024 * 1024), b""):
        digest.update(chunk)
    return f"{digest.hexdigest()[:24]}{suffix.lower()}"


def collect_media(config, payload: dict[str, Any], include_media: bool = True) -> dict[str, dict[str, Path]]:
    """Map media references to content keys and record which files to archive."""
    directories = media_dirs(config) if include_media else {}
    libraries: dict[str, dict[str, Path]] = {kind: {} for kind in MEDIA_KINDS}
    cache: dict[str, dict[str, str | None]] = {kind: {} for kind in MEDIA_KINDS}

    def resolve(kind: str, value: Any) -> str | None:
        name = _basename(value)
        if not include_media or not name:
            return None
        if name in cache[kind]:
            return cache[kind][name]
        path = directories[kind] / name
        if not path.is_file():
            cache[kind][name] = None
            return None
        with path.open("rb") as handle:
            key = _media_key(handle, path.suffix)
        cache[kind][name] = key
        libraries[kind][key] = path
        return key

    for game in (payload.get("library") or {}).get("games") or []:
        game["cover"] = resolve("covers", game.get("cover"))
        game["background"] = resolve("backgrounds", game.get("background"))
    for user in (payload.get("accounts") or {}).get("users") or []:
        user["avatar"] = resolve("avatars", user.get("avatar"))

    payload["media"] = {
        kind: [
            {"key": key, "name": path.name, "size": path.stat().st_size}
            for key, path in sorted(libraries[kind].items())
        ]
        for kind in MEDIA_KINDS
    }
    return libraries


async def prepare_backup(config, scope: str, include_media: bool):
    payload = await build_payload(config, scope=scope)
    media = await asyncio.to_thread(collect_media, config, payload, include_media)
    return payload, media


def write_backup(output: Path, payload: dict[str, Any], media: dict[str, dict[str, Path]],
                 *, include_media: bool) -> None:
    manifest = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
    with staged_backup(output) as tmp:
        if include_media:
            with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as archive:
                archive.writestr(JSON_NAME, manifest)
                for kind, files in media.items():
                    for key, path in files.items():
                        archive.write(path, f"media/{kind}/{key}", compress_type=zipfile.ZIP_STORED)
        else:
            tmp.write_text(manifest, encoding="utf-8")

        written = read_backup_payload(tmp)
        if written != payload:
            fail("备份内容与导出数据不一致", 3)
        verified = normalise_payload(written)
        if include_media:
            with backup_limits.open_backup_zip(tmp) as archive:
                for kind, entries in verified["media"].items():
                    for key, metadata in entries.items():
                        info = archive.getinfo(f"media/{kind}/{key}")
                        with archive.open(info) as handle:
                            if info.file_size != metadata["size"] or _media_key(handle, Path(key).suffix) != key:
                                fail("备份期间图片内容发生变化，请重试", 3)
