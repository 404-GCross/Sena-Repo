"""Reconcile scanned copies only when both metadata and original files agree."""

from collections import defaultdict
from itertools import combinations
from pathlib import PurePosixPath
import re
import unicodedata

from sqlalchemy import false, select, update
from sqlalchemy.orm import selectinload

from models.game import Game, GameTag, GameVersion

ID_FIELDS = ("nextmoe_id", "vndb_id", "bangumi_id", "steam_id", "hikarinagi_id")


def _key(text):
    # Keep edition markers such as '+'; punctuation is not universally cosmetic.
    return ''.join(unicodedata.normalize('NFKC', text or '').casefold().split())


def _titles(game):
    return {_key(t) for t in [game.name, *re.split(r'[、\n]', game.alias or '')]} - {''}


def archive_title(filename):
    stem = PurePosixPath(filename).stem
    return _key(re.sub(r'\s*(?:安卓直装版|安卓直装|直装版|PC版)\s*(?:v?\d+(?:\.\d+)*)?$', '', stem, flags=re.I))


def matches_source_titles(files, result):
    titles = {_key(t) for t in (result.title, *result.aliases, *result.cover_titles)} - {''}
    for item in files:
        path = PurePosixPath(item['relative'])
        if archive_title(path.name) not in titles and _key(path.parent.name) not in titles:
            return False
    return bool(files)


def _file_evidence(game, titles):
    parents = set()
    for version in game.versions:
        path = PurePosixPath((version.source_path or version.file_path).replace('\\', '/'))
        if archive_title(path.name) not in titles:
            return set()
        parents.add(path.parent.as_posix())
    return parents


def _same_edition(first, second):
    if any(getattr(first, f) and getattr(second, f) and getattr(first, f) != getattr(second, f) for f in ID_FIELDS):
        return False
    if first.release_date and second.release_date and first.release_date != second.release_date:
        return False
    if first.nsfw_manual or second.nsfw_manual:
        return False
    titles = _titles(first) & _titles(second)
    if _key(first.name) not in titles or _key(second.name) not in titles:
        return False
    left, right = _file_evidence(first, titles), _file_evidence(second, titles)
    if not left or not right:
        return False
    if {(v.source_type, v.source_id) for v in first.versions} != {(v.source_type, v.source_id) for v in second.versions}:
        return False
    if left & right:
        return True
    # Cross-directory copies need corroboration beyond identical catalog IDs.
    if not first.release_date or first.release_date != second.release_date:
        return False
    return bool(first.developer and _key(first.developer) == _key(second.developer))


async def reconcile_library(session, root_ids):
    if not root_ids:
        return
    # Serialize the identity/lock checks and the ownership change with other SQLite writers.
    await session.execute(update(Game).where(false()).values(is_deleted=False))
    games = (await session.scalars(select(Game).where(
        Game.root_id.in_(root_ids), Game.entry_source == 'library', Game.is_deleted.is_(False),
        Game.name_locked.is_(False), Game.metadata_locked.is_(False), Game.merged_into_id.is_(None),
    ).options(selectinload(Game.versions), selectinload(Game.tags)).order_by(Game.id)
        .execution_options(populate_existing=True))).all()
    buckets = defaultdict(list)
    members = defaultdict(list)
    for game in games:
        ids = [(f, getattr(game, f)) for f in ID_FIELDS
               if re.fullmatch(r'v?[1-9][0-9]*' if f == 'vndb_id' else r'[1-9][0-9]*', getattr(game, f) or '')]
        keys = [(game.root_id, pair) for pair in combinations(ids, 2)]
        candidates = {other for key in keys for other in buckets[key]}
        compatible = [other for other in candidates if _same_edition(other, game)
                      and all(_same_edition(member, game) for member in members[other])]
        if len(compatible) != 1:
            for key in keys:
                buckets[key].append(game)
            continue
        target = compatible[0]
        members[target].append(game)
        await session.execute(update(GameVersion).where(GameVersion.game_id == game.id).values(game_id=target.id))
        known = {t.tag_id: t for t in target.tags}
        for tag in game.tags:
            existing = known.get(tag.tag_id)
            if existing is None:
                known[tag.tag_id] = GameTag(tag_id=tag.tag_id, source=tag.source, weight=tag.weight, is_spoiler=tag.is_spoiler)
                target.tags.append(known[tag.tag_id])
            elif tag.source == 'user':
                existing.source = 'user'
        for field in ('cover_path', 'bg_path', 'description', 'developer', 'alias', 'length', 'length_minutes', 'release_date', *ID_FIELDS):
            if not getattr(target, field):
                setattr(target, field, getattr(game, field))
        target.is_nsfw = bool(target.is_nsfw or game.is_nsfw)
        target.nsfw_manual = bool(target.nsfw_manual or game.nsfw_manual)
        game.is_deleted = True
        game.merged_into_id = target.id
        await session.execute(update(Game).where(Game.merged_into_id == game.id).values(merged_into_id=target.id))


def directory_owner(folder, owners_by_file):
    """A regular scan can rediscover one agent-owned archive as its enclosing game directory."""
    if not folder.archives:
        return None
    owners = {owners_by_file[a.filepath] for a in folder.archives if a.filepath in owners_by_file}
    if len(owners) != 1:
        return None
    owner = owners.pop()
    if owner.name_locked or owner.metadata_locked or owner.nsfw_manual or owner.entry_source != 'library':
        return None
    title = _key(folder.name)
    if title not in _titles(owner) or any(archive_title(a.filename) != title for a in folder.archives):
        return None
    return owner
