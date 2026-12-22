"""Read-only classification of directory rows shadowing already owned archives."""
import hashlib
import json
import posixpath
import re
from collections import defaultdict
from dataclasses import dataclass
from datetime import datetime

from sqlalchemy import select, update
from sqlalchemy.orm import selectinload

from models.agent import AgentResult
from models.game import Game, GameTag, GameVersion
from models.root_directory import RootDirectory
from services.library_identity import ID_FIELDS, _key, _titles, archive_title
from services.scanner import get_ignore_paths


@dataclass
class Candidate:
    row: Game
    owners: list[Game]
    reason: str

    @property
    def safe(self):
        return not self.reason


def _reason(row, owners, root, ignored):
    if len(owners) != 1:
        return '版本分属多款作品'
    target = owners[0]
    for game in (row, target):
        if game.metadata_locked or game.name_locked or game.nsfw_manual:
            return '有人工锁定或手动尺度设置'
        if game.entry_source != 'library' or any(game.folder_path == p or game.folder_path.startswith(p.rstrip('/') + '/') for p in ignored):
            return '手动条目或已忽略路径'
    if not row.imported_at or not target.imported_at or row.imported_at < target.imported_at:
        return '目录条目早于版本归属'
    if any(v.source_type != root.source_type or v.source_id != root.source_id for v in target.versions):
        return '来源不同'
    if any(v.file_path == p or v.file_path.startswith(p.rstrip('/') + '/') for v in target.versions for p in ignored):
        return '包含已忽略文件'
    shared = 0
    for field in ID_FIELDS:
        a, b = (str(getattr(g, field) or '').strip() for g in (row, target))
        if field == 'vndb_id':
            a, b = a.removeprefix('v'), b.removeprefix('v')
        if a and b:
            if a != b:
                return '资料源作品 ID 冲突'
            shared += bool(re.fullmatch('[1-9][0-9]*', a))
    if shared < 2:
        return '缺少两个相互印证的作品 ID'
    if not row.release_date or row.release_date != target.release_date:
        return '发行日期缺失或不一致'
    parent = posixpath.basename(posixpath.dirname(row.folder_path.replace('\\', '/')))
    if row.developer and target.developer and _key(row.developer) not in {_key(parent), _key(target.developer)}:
        return '开发商资料冲突'
    titles = _titles(row) & _titles(target)
    if _key(row.name) not in titles or _key(target.name) not in titles:
        return '作品或版名缺少共同依据'
    folder = _key(posixpath.basename(row.folder_path))
    if folder not in titles and not all(archive_title(v.filename) in titles for v in target.versions):
        return '文件名与目录不能印证版本'
    return ''


async def repair_plan(session, root_ids=None):
    roots = {r.id: r for r in await session.scalars(select(RootDirectory))}
    ignored = await get_ignore_paths(session)
    query = select(Game).where(Game.is_deleted.is_(False), Game.merged_into_id.is_(None)).options(
        selectinload(Game.versions).defer(GameVersion.source_revision), selectinload(Game.tags)
    ).order_by(Game.id).execution_options(populate_existing=True)
    if root_ids is not None:
        query = query.where(Game.root_id.in_(root_ids))
    games = (await session.scalars(query)).all()
    parents = defaultdict(dict)
    for game in games:
        for v in game.versions:
            parents[game.root_id, posixpath.dirname(v.file_path.replace('\\', '/'))][game.id] = game
    candidates = [g for g in games if not g.versions and g.entry_source == 'library' and g.root_id in roots
                  and (g.root_id, g.folder_path.replace('\\', '/')) in parents]
    if not candidates:
        return []
    # A loose executable can legitimately live alongside downloadable archives.
    loose, archived = set(), set()
    for key, root_id, groups in await session.execute(select(
            AgentResult.key, AgentResult.data['root_id'].as_string(), AgentResult.data['groups']).where(
            AgentResult.data['groups'].as_string().is_not(None))):
        for entry in groups or []:
            if not isinstance(entry, dict):
                continue
            if entry.get('directory_only') is True:
                loose.add((str(root_id or ''), key))
            elif entry.get('directory_only') is False and (root_id or len(roots) == 1):
                archived.add((str(root_id or next(iter(roots))), key))
    plan = []
    for row in candidates:
        root = roots[row.root_id]
        path = row.folder_path.replace('\\', '/')
        relative = posixpath.relpath(path, root.path.replace('\\', '/'))
        if relative.startswith('../') or relative in ('.', '..') or (str(root.id), relative) in loose or ('', relative) in loose:
            continue
        owners = list(parents[row.root_id, path].values())
        reason = _reason(row, owners, root, ignored)
        if not reason and (str(root.id), relative) not in archived:
            reason = '缺少同库同路径的压缩包识别记录'
        plan.append(Candidate(row, owners, reason))
    grouped = defaultdict(list)
    for item in plan:
        if item.safe:
            grouped[item.owners[0].id].append(item)
    for items in grouped.values():
        if len(items) > 1:
            for item in items:
                item.reason = '多个目录指向同一归属，需逐项核对'
    return plan


def preview_id(plan):
    def signature(g):
        return [g.id, g.folder_path, g.updated_at, sorted((v.id, v.file_path, v.file_size) for v in g.versions),
                sorted((t.tag_id, t.source, t.weight, t.is_spoiler) for t in g.tags)]
    rows = [[signature(p.row), [signature(g) for g in p.owners], p.reason] for p in plan]
    return hashlib.sha256(json.dumps(rows, default=str).encode()).hexdigest()[:20]


async def apply_plan(session, plan):
    for item in plan:
        if not item.safe:
            continue
        source, target = item.row, item.owners[0]
        for name in ('description', 'alias', 'developer', 'length', 'length_minutes', 'cover_path', 'bg_path', *ID_FIELDS):
            if not getattr(target, name) and getattr(source, name):
                setattr(target, name, getattr(source, name))
                if name in ('cover_path', 'bg_path'):
                    target.nsfw_image_checked = False
        target.is_nsfw = bool(target.is_nsfw or source.is_nsfw)
        tags = {t.tag_id: t for t in target.tags}
        for tag in source.tags:
            if tag.tag_id not in tags:
                target.tags.append(GameTag(tag_id=tag.tag_id, source=tag.source, weight=tag.weight, is_spoiler=tag.is_spoiler))
            elif tag.source == 'user':
                tags[tag.tag_id].source = 'user'
        source.is_deleted = True
        source.merged_into_id = target.id
        source.updated_at = datetime.utcnow()
        await session.execute(update(Game).where(Game.merged_into_id == source.id).values(merged_into_id=target.id))
