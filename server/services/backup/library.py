from __future__ import annotations

from typing import Any

from models.file_source import FileSource, SteamPatchRoot
from models.game import (
    Company,
    Game,
    GameTag,
    GameVersion,
    PlatformCategory,
    PlatformCategoryRule,
)
from models.ignore_list import IgnoreList
from models.root_directory import RootDirectory
from models.tag import Tag
from services.backup.common import _basename, _parse_dt, media_dirs
from services.file_source import canonical_source_path
from services.platforms import ensure_category
from sqlalchemy import delete, select, update
from utils.regex_patterns import DEFAULT_PLATFORM, LEGACY_UNCATEGORIZED
from utils.secrets import (
    encrypt_secret,
)


def _platform_name(value: Any) -> str:
    name = str(value or "").strip()
    if not name or name == LEGACY_UNCATEGORIZED or name.lower() == "pc":
        return DEFAULT_PLATFORM
    return name


async def import_file_sources(
    session,
    entries: list[dict[str, Any]],
    *,
    replace: bool,
) -> tuple[dict[str, int], dict[str, int], list[str]]:
    """Restore file sources and return a backup-key → local-id map."""
    stats = {"sources_new": 0, "sources_updated": 0}
    notes: list[str] = []
    entries = [
        entry
        for entry in entries
        if str(entry.get("name") or "").strip() and str(entry.get("key") or "").strip()
    ]
    backup_name_counts: dict[str, int] = {}
    for entry in entries:
        name = str(entry["name"]).strip()
        backup_name_counts[name] = backup_name_counts.get(name, 0) + 1

    existing: dict[str, list[FileSource]] = {}
    for source in (await session.execute(select(FileSource))).scalars():
        if source.name:
            existing.setdefault(source.name, []).append(source)
    by_key: dict[str, int] = {}

    for entry in entries:
        name = str(entry.get("name")).strip()
        key = str(entry.get("key")).strip()
        fields: dict[str, Any] = {
            "type": str(entry.get("type") or "local"),
            "base_url": entry.get("base_url"),
            "username": entry.get("username"),
            "enabled": bool(entry.get("enabled", True)),
        }
        password = entry.get("password")
        if isinstance(password, str) and password:
            fields["password"] = encrypt_secret(password)

        candidates = existing.get(name, [])
        source = None
        if len(candidates) == 1 and backup_name_counts[name] == 1 and not entry.get("match_by_address"):
            source = candidates[0]
        elif candidates:
            # Duplicate names exist on one side; pair them by address instead.
            source = next(
                (
                    item
                    for item in candidates
                    if (item.base_url or "") == (fields.get("base_url") or "")
                ),
                None,
            )

        if source is None:
            source = FileSource(name=name, **fields)
            session.add(source)
            await session.flush()
            existing.setdefault(name, []).append(source)
            stats["sources_new"] += 1
            if backup_name_counts[name] > 1 or len(existing[name]) > 1:
                notes.append(
                    f"文件源「{name}」存在多个同名配置，"
                    f"已按地址 {fields.get('base_url') or '（空）'} 单独创建"
                )
            else:
                notes.append(f"已创建文件源「{name}」")
        elif replace:
            for field_name, value in fields.items():
                setattr(source, field_name, value)
            stats["sources_updated"] += 1
        else:
            if (source.base_url or "") != (fields.get("base_url") or ""):
                notes.append(
                    f"文件源「{name}」与本机地址不同，已保留本机配置"
                )
            else:
                notes.append(f"文件源「{name}」已存在，保留本机配置")
        by_key[key] = source.id

    return stats, by_key, notes


async def import_platform_categories(
    session, entries: list[dict[str, Any]], *, replace: bool
) -> tuple[dict[str, int], list[str]]:
    stats = {"categories_new": 0, "categories_updated": 0, "rules_new": 0}
    notes: list[str] = []
    if not entries:
        return stats, notes

    if replace:
        await session.execute(delete(PlatformCategoryRule))
        await session.execute(
            delete(PlatformCategory).where(PlatformCategory.is_system == False)  # noqa: E712
        )
        await session.flush()

    existing = {
        category.name: category
        for category in (await session.execute(select(PlatformCategory))).scalars()
    }

    for entry in entries:
        if not isinstance(entry, dict):
            continue
        name = str(entry.get("name") or "").strip()
        if not name or name == LEGACY_UNCATEGORIZED:
            continue
        name = _platform_name(name)
        category = existing.get(name)
        sort_order = int(entry.get("sort_order") or 0)
        created = category is None
        previous_order = None if created else category.sort_order
        if created:
            category = await ensure_category(session, name)
            existing[name] = category
            stats["categories_new"] += 1
        category.sort_order = sort_order
        rules_added = 0

        rules = entry.get("rules")
        if not isinstance(rules, list) or not rules:
            if not created and previous_order != sort_order:
                stats["categories_updated"] += 1
            continue
        known = {
            (rule.kind, rule.pattern)
            for rule in (
                await session.execute(
                    select(PlatformCategoryRule).where(
                        PlatformCategoryRule.category_id == category.id
                    )
                )
            ).scalars()
        }
        for rule_entry in rules:
            if not isinstance(rule_entry, dict):
                continue
            kind = str(rule_entry.get("kind") or "").strip().lower()
            pattern = str(rule_entry.get("pattern") or "").strip()
            if kind not in ("keyword", "regex") or not pattern:
                continue
            if (kind, pattern) in known:
                continue
            session.add(
                PlatformCategoryRule(
                    category_id=category.id,
                    kind=kind,
                    pattern=pattern,
                    sort_order=int(rule_entry.get("sort_order") or len(known)),
                )
            )
            known.add((kind, pattern))
            stats["rules_new"] += 1
            rules_added += 1
        if not created and (previous_order != sort_order or rules_added):
            stats["categories_updated"] += 1
    await session.flush()
    if stats["categories_new"] or stats["categories_updated"] or stats["rules_new"]:
        notes.append(
            "分类: 新增 {categories_new} / 更新 {categories_updated} 个分类、"
            "{rules_new} 条匹配规则".format(**stats)
        )
    return stats, notes


async def import_library(
    config,
    session,
    library: dict[str, Any],
    *,
    replace: bool,
    source_map: dict[str, int],
    available_media: dict[str, set[str]],
    overwrite_media: bool,
) -> tuple[dict[str, int], list[str]]:
    stats = {
        "roots_new": 0, "roots_matched": 0, "roots_skipped": 0,
        "games_new": 0, "games_updated": 0, "games_skipped": 0,
        "versions_new": 0, "versions_updated": 0,
        "tags_new": 0, "tags_updated": 0, "game_tags": 0,
        "companies_new": 0, "ignored_new": 0,
        "categories_new": 0, "categories_updated": 0, "rules_new": 0,
        "media_skipped": 0,
    }
    notes: list[str] = []

    category_stats, category_notes = await import_platform_categories(
        session, library.get("platform_categories") or [], replace=replace
    )
    stats.update(category_stats)
    notes.extend(category_notes)
    known_categories = {
        category.name
        for category in (await session.execute(select(PlatformCategory))).scalars()
    }

    existing_roots = {
        root.path: root for root in (await session.execute(select(RootDirectory))).scalars()
    }
    root_by_key: dict[str, RootDirectory] = {}
    prefix_map: list[tuple[str, str]] = []

    for entry in library.get("roots") or []:
        key = str(entry.get("key") or "").strip()
        old_path = str(entry.get("path") or "").strip()
        if not key or not old_path:
            continue
        source_type = str(entry.get("source_type") or "local")
        source_id = None
        source_name = entry.get("source_name")
        if source_type == "openlist":
            source_key = entry.get("source_key")
            source_id = source_map.get(str(source_key)) if source_key else None
            if source_id is None:
                stats["roots_skipped"] += 1
                notes.append(
                    f"缺少 OpenList 文件源「{source_name or source_key}」，"
                    f"已跳过目录库 {old_path}"
                )
                continue
            source_name = entry.get("source_name") or source_name
        new_path = canonical_source_path(
            source_type, source_id, entry.get("source_path") or old_path
        )
        root = existing_roots.get(new_path)
        if root is None:
            root = RootDirectory(
                path=new_path,
                source_type=source_type,
                source_id=source_id,
                source_name=source_name,
                source_path=entry.get("source_path"),
                enable_batch_scrape=bool(entry.get("enable_batch_scrape", True)),
            )
            session.add(root)
            await session.flush()
            existing_roots[new_path] = root
            stats["roots_new"] += 1
        else:
            root.source_type = source_type
            root.source_id = source_id
            root.source_name = source_name
            root.source_path = entry.get("source_path")
            root.enable_batch_scrape = bool(entry.get("enable_batch_scrape", True))
            stats["roots_matched"] += 1
        root_by_key[key] = root
        if new_path != old_path:
            prefix_map.append((old_path, new_path))

    def remap(value: Any) -> str:
        text = str(value or "")
        for old, new in sorted(prefix_map, key=lambda item: len(item[0]), reverse=True):
            if text == old:
                return new
            if text.startswith(old + "/"):
                return new + text[len(old):]
        return text

    companies = {c.name: c for c in (await session.execute(select(Company))).scalars()}
    for entry in library.get("companies") or []:
        name = str(entry.get("name") or "").strip()
        if not name or name in companies:
            continue
        company = Company(name=name)
        created_at = _parse_dt(entry.get("created_at"))
        if created_at is not None:
            company.created_at = created_at
        session.add(company)
        await session.flush()
        companies[name] = company
        stats["companies_new"] += 1
    games_by_path = {
        game.folder_path: game for game in (await session.execute(select(Game))).scalars()
    }
    directories = media_dirs(config)
    game_ids: dict[str, int] = {}
    restored_games = {}
    locked_game_ids: set[int] = set()

    for entry in library.get("games") or []:
        key = str(entry.get("key") or "").strip()
        old_folder = str(entry.get("folder_path") or "").strip()
        if not key or not old_folder:
            continue
        entry_source = str(entry.get("entry_source") or "library")
        root = root_by_key.get(str(entry.get("root_key") or ""))
        if root is None:
            if entry_source in ("manual", "metadata"):
                # Virtual entries carry no directory library; the API stores root_id 0.
                root_id = 0
            else:
                stats["games_skipped"] += 1
                notes.append(f"缺少目录库，已跳过游戏 {entry.get('name') or old_folder}")
                continue
        else:
            root_id = root.id

        company = None
        company_name = entry.get("company")
        if company_name:
            company = companies.get(company_name)
            if company is None:
                company = Company(name=company_name)
                session.add(company)
                await session.flush()
                companies[company_name] = company
                stats["companies_new"] += 1

        folder_path = remap(old_folder)
        cover_key = entry.get("cover")
        background_key = entry.get("background")
        fields = {
            "name": entry.get("name") or _basename(folder_path) or folder_path,
            "company_id": company.id if company else None,
            "root_id": root_id,
            "folder_path": folder_path,
            "entry_source": entry_source,
            "cover_path": str(directories["covers"] / cover_key)
            if cover_key in available_media["covers"] else None,
            "bg_path": str(directories["backgrounds"] / background_key)
            if background_key in available_media["backgrounds"] else None,
            "is_nsfw": bool(entry.get("is_nsfw", False)),
            "nsfw_manual": entry.get("nsfw_manual") is True,
            "nsfw_image_checked": entry.get("nsfw_image_checked") is True,
            "developer": entry.get("developer"),
            "alias": entry.get("alias"),
            "description": entry.get("description"),
            "release_date": entry.get("release_date"),
            "vndb_id": entry.get("vndb_id"),
            "steam_id": entry.get("steam_id"),
            "bangumi_id": entry.get("bangumi_id"),
            "hikarinagi_id": entry.get("hikarinagi_id"),
            "nextmoe_id": entry.get("nextmoe_id"),
            "length": entry.get("length") or 0,
            "length_minutes": entry.get("length_minutes") or 0,
            "metadata_locked": bool(entry.get("metadata_locked", False)),
            "name_locked": bool(entry.get("name_locked", False)),
            "is_deleted": bool(entry.get("is_deleted", False)),
        }
        game = games_by_path.get(folder_path)
        if game is None:
            game = Game(**fields)
            imported_at = _parse_dt(entry.get("imported_at"))
            if imported_at is not None:
                game.imported_at = imported_at
            session.add(game)
            await session.flush()
            games_by_path[folder_path] = game
            stats["games_new"] += 1
        elif game.metadata_locked:
            # Keep local metadata of locked games; never unlock on restore.
            locked_game_ids.add(game.id)
            stats["games_skipped"] += 1
            notes.append(f"游戏「{game.name}」已锁定，已保留本机元数据")
        else:
            if game.name_locked:
                fields.pop("name", None)
                fields.pop("company_id", None)
                fields["name_locked"] = True
            if not overwrite_media:
                if game.cover_path:
                    fields.pop("cover_path", None)
                if game.bg_path:
                    fields.pop("bg_path", None)
                if game.cover_path or game.bg_path:
                    stats["media_skipped"] += 1
            for field_name, value in fields.items():
                setattr(game, field_name, value)
            stats["games_updated"] += 1
        updated_at = _parse_dt(entry.get("updated_at"))
        if updated_at is not None:
            game.updated_at = updated_at
        game_ids[key] = game.id
        restored_games[key] = game

    for entry in library.get('games') or []:
        game = restored_games.get(entry['key'])
        if game is None or game.id in locked_game_ids:
            continue
        if 'merged_into_key' in entry or not game.is_deleted:
            game.merged_into_id = game_ids.get(entry.get('merged_into_key'))
        if game.merged_into_id:
            # Merge-mode restore can have extra local versions absent from the archive.
            await session.execute(update(GameVersion).where(GameVersion.game_id == game.id).values(game_id=game.merged_into_id))

    merged_owners = {g.id: g.merged_into_id for g in restored_games.values() if g.merged_into_id}
    versions = {
        version.file_path: version
        for version in (await session.execute(select(GameVersion))).scalars()
    }
    for entry in library.get("versions") or []:
        game_id = game_ids.get(str(entry.get("game_key") or ""))
        if game_id is None:
            continue
        file_path = remap(entry.get("file_path"))
        if not file_path:
            continue
        source_key = entry.get("source_key")
        source_id = source_map.get(str(source_key)) if source_key else None
        platform = _platform_name(entry.get("platform"))
        if platform not in known_categories:
            await ensure_category(session, platform)
            known_categories.add(platform)
        data = {
            "game_id": game_id,
            "platform": platform,
            "platform_is_fallback": (
                platform == DEFAULT_PLATFORM
                and (
                    entry.get("platform_is_fallback") is True
                    or str(entry.get("platform") or "").strip() in {"", LEGACY_UNCATEGORIZED}
                )
            ),
            "filename": entry.get("filename") or _basename(file_path) or file_path,
            "file_path": file_path,
            "source_type": entry.get("source_type") or "local",
            "source_id": source_id,
            "source_path": remap(entry.get("source_path")) or None,
            "file_size": entry.get("file_size") or 0,
            "extract_password": entry.get("extract_password"),
            "checksum_algo": entry.get("checksum_algo"),
            "source_revision": entry.get("source_revision"),
            "checksum": entry.get("checksum"),
            "checksum_updated_at": _parse_dt(entry.get("checksum_updated_at")),
        }
        version = versions.get(file_path)
        if version is None:
            session.add(GameVersion(**data))
            stats["versions_new"] += 1
        elif version.game_id != game_id and merged_owners.get(version.game_id) != game_id:
            notes.append('版本已有其他本机归属，保留原记录')
            continue
        else:
            for field_name, value in data.items():
                setattr(version, field_name, value)
            stats["versions_updated"] += 1

    tags = {tag.name: tag for tag in (await session.execute(select(Tag))).scalars()}
    for entry in library.get("tags") or []:
        name = str(entry.get("name") or "").strip()
        if not name:
            continue
        tag = tags.get(name)
        if tag is None:
            tag = Tag(name=name, color=entry.get("color") or "#3B82F6")
            session.add(tag)
            await session.flush()
            tags[name] = tag
            stats["tags_new"] += 1
        elif entry.get("color"):
            tag.color = entry["color"]
            stats["tags_updated"] += 1

    associations = {
        (row.game_id, row.tag_id): row
        for row in (await session.execute(select(GameTag))).scalars()
    }
    for entry in library.get("game_tags") or []:
        game_id = game_ids.get(str(entry.get("game_key") or ""))
        tag = tags.get(str(entry.get("tag") or ""))
        if game_id is None or tag is None or game_id in locked_game_ids:
            continue
        source = str(entry.get("source") or "user")
        weight = float(entry.get("weight") or 0.0)
        is_spoiler = bool(entry.get("is_spoiler", False))
        row = associations.get((game_id, tag.id))
        if row is None:
            session.add(GameTag(game_id=game_id, tag_id=tag.id, source=source,
                                weight=weight, is_spoiler=is_spoiler))
            stats["game_tags"] += 1
        else:
            row.source = source
            row.weight = weight
            row.is_spoiler = is_spoiler

    known_ignored = {
        item.path for item in (await session.execute(select(IgnoreList))).scalars()
    }
    for entry in library.get("ignore_list") or []:
        path = remap(entry.get("path"))
        if not path or path in known_ignored:
            continue
        item = IgnoreList(path=path)
        deleted_at = _parse_dt(entry.get("deleted_at"))
        if deleted_at is not None:
            item.deleted_at = deleted_at
        session.add(item)
        known_ignored.add(path)
        stats["ignored_new"] += 1

    return stats, notes


async def import_patch_roots(
    session,
    entries: list[dict[str, Any]],
    source_map: dict[str, int],
) -> tuple[dict[str, int], list[str]]:
    stats = {"patch_roots_new": 0, "patch_roots_matched": 0, "patch_roots_skipped": 0}
    notes: list[str] = []
    if not entries:
        return stats, notes

    existing = {
        (root.source_type, root.source_id, root.path): root
        for root in (await session.execute(select(SteamPatchRoot))).scalars()
    }
    for entry in entries:
        path = str(entry.get("path") or "").strip()
        if not path:
            stats["patch_roots_skipped"] += 1
            continue
        source_type = str(entry.get("source_type") or "local")
        source_id = None
        source_name = entry.get("source_name")
        if source_type == "openlist":
            source_key = entry.get("source_key")
            source_id = source_map.get(str(source_key)) if source_key else None
            if source_id is None:
                stats["patch_roots_skipped"] += 1
                notes.append(
                    f"缺少 OpenList 文件源「{source_name or source_key}」，"
                    f"已跳过补丁库目录 {path}"
                )
                continue
        analysis_mode = str(entry.get("analysis_mode") or "auto")
        key = (source_type, source_id, path)
        root = existing.get(key)
        if root is None:
            root = SteamPatchRoot(
                path=path,
                source_type=source_type,
                source_id=source_id,
                source_name=str(source_name) if source_name else None,
                analysis_mode=analysis_mode,
            )
            session.add(root)
            existing[key] = root
            stats["patch_roots_new"] += 1
            continue
        root.source_name = str(source_name) if source_name else None
        root.analysis_mode = analysis_mode
        stats["patch_roots_matched"] += 1
    return stats, notes
