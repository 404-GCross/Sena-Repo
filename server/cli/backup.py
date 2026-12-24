"""Backup and restore commands for senacli.

A backup is a single zip archive:

    backup.json            structured data (patch rules, library, accounts)
    media/covers/<key>     cover images referenced by the library
    media/backgrounds/<key> background images
    media/avatars/<key>    user avatars

Entries reference each other by backup-local keys (``src-1``, ``root-2``,
``game-3``) and media by content hash, so a restore never has to guess which
local row or file a backup entry meant. Only the current schema is accepted;
older archives must be re-exported with this version.

`senacli backup` writes a zip by default; `--json-only` falls back to a plain
JSON file without media. `senacli restore` asks for the few decisions that
matter and `-y` accepts the defaults (everything, merge, keep existing images).
"""

from __future__ import annotations

import asyncio
from pathlib import Path
from typing import Any

from cli.common import choose, confirm, echo, prepare_app
from services.backup.common import (
    EXPORT_SCOPES,
    MEDIA_KINDS,
    MEDIA_OVERWRITE,
    MEDIA_SKIP,
    MODE_MERGE,
    MODE_REPLACE,
    SCOPE_ALL,
    SCOPE_LIBRARY,
    SCOPE_PATCH,
    _has_library_section,
    backup_file_name,
    new_backup_path,
)
from services.backup.export import prepare_backup, write_backup
from services.backup.restore import apply_restore
from services.backup.validation import normalise_payload, read_backup_payload
from utils.operation_error import fail


def resolve_output(args, config, suffix: str, scope: str = SCOPE_ALL) -> Path:
    directory = getattr(args, "directory", None)
    output = getattr(args, "output", None)
    if directory and output:
        fail("不能同时指定备份目录和 -o 输出文件", 2)
    if directory:
        target = Path(directory).expanduser()
        if target.suffix.lower() in {".json", ".zip"}:
            fail("backup 后面的路径表示目录；指定文件请使用 -o", 2)
        return target / backup_file_name(suffix, scope)
    if output:
        target = Path(output).expanduser()
        if target.exists() and target.is_dir():
            return target / backup_file_name(suffix, scope)
        return target
    return new_backup_path(config, suffix, scope)


async def cmd_backup(args) -> int:
    config = await prepare_app()
    json_only = bool(getattr(args, "json_only", False))
    scope = getattr(args, "scope", SCOPE_ALL) or SCOPE_ALL
    if scope not in EXPORT_SCOPES:
        fail(f"不支持的备份范围: {scope}", 2)
    include_media = (not json_only) and scope != SCOPE_PATCH
    output = resolve_output(args, config, ".zip" if include_media else ".json", scope)

    payload, media = await prepare_backup(config, scope, include_media)
    await asyncio.to_thread(
        write_backup, output, payload, media, include_media=include_media
    )

    library = payload["library"]
    echo(f"已导出备份: {output}")
    echo(f"范围: {scope}")
    echo(f"补丁规则: {len(payload['steam_patch'].get('rules') or [])} 条"
         + ("，含类型关键词" if payload["steam_patch"].get("keywords") else ""))
    echo(f"游戏库: {len(library.get('games') or [])} 个游戏 / "
         f"{len(library.get('versions') or [])} 个版本 / {len(library.get('tags') or [])} 个标签")
    echo(f"账号: {len(payload['accounts'].get('users') or [])} 个")
    if not include_media:
        echo("媒体: 未包含（--json-only）")
    else:
        echo(f"媒体: {sum(len(files) for files in media.values())} 个文件")
    echo("提示: 备份包含账号密码哈希与解压密码，请妥善保管。")
    return 0

def _ask_scope(payload: dict[str, Any], *, yes: bool) -> str:
    has_library = _has_library_section(payload["library"]) or bool(payload["accounts"])
    has_patch = bool(
        payload["rules"] or payload["keywords"] or payload.get("patch_roots")
    )
    if not (has_patch and has_library) or yes:
        return SCOPE_ALL
    return choose(
        "恢复哪些内容？",
        [
            (SCOPE_ALL, "全部（补丁规则 + 游戏库 + 账号）"),
            (SCOPE_PATCH, "仅补丁规则"),
            (SCOPE_LIBRARY, "仅游戏库与账号"),
        ],
        default=SCOPE_ALL,
    )


def _ask_mode(*, yes: bool) -> str:
    if yes:
        return MODE_MERGE
    return choose(
        "已存在的条目怎么处理？",
        [
            (MODE_MERGE, "合并更新（按路径匹配，保留现有条目）"),
            (MODE_REPLACE, "清空重建（先删除现有游戏库、账号与忽略列表）"),
        ],
        default=MODE_MERGE,
    )


def _ask_media_policy(*, yes: bool) -> str:
    if yes:
        return MEDIA_SKIP
    return choose(
        "游戏已有封面/背景时：",
        [(MEDIA_SKIP, "保留本机已有的图片"), (MEDIA_OVERWRITE, "换成备份里的图片")],
        default=MEDIA_SKIP,
    )


async def cmd_restore(args) -> int:
    config = await prepare_app()
    archive = Path(args.file).expanduser()
    payload = normalise_payload(read_backup_payload(archive))
    yes = bool(getattr(args, "yes", False))

    library = payload["library"]
    accounts = payload["accounts"]
    media_total = sum(len(payload["media"].get(kind) or {}) for kind in MEDIA_KINDS)

    echo("备份内容")
    echo(f"  补丁规则: {len(payload['rules'])} 条"
         + ("（含类型关键词）" if payload["keywords"] else ""))
    echo(f"  游戏库: {len(library.get('games') or [])} 个游戏 / "
         f"{len(library.get('versions') or [])} 个版本 / {len(library.get('tags') or [])} 个标签")
    echo(f"  账号: {len(accounts.get('users') or [])} 个")
    echo(f"  媒体: {media_total} 个文件")

    scope = _ask_scope(payload, yes=yes)
    mode = _ask_mode(yes=yes)
    media_policy = _ask_media_policy(yes=yes) if media_total else MEDIA_SKIP
    if not yes and not confirm("确认开始恢复？", default=True):
        echo("已取消")
        return 130

    result = await apply_restore(
        config, archive, payload, scope=scope, mode=mode, media_policy=media_policy
    )
    for line in result["lines"]:
        echo(line)
    if result["relogin_required"]:
        echo("注意: 登录态已失效，请重新登录客户端")
    return 0
