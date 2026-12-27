"""Publish new image files before switching database references."""

import asyncio
import io
import logging
import tempfile
import uuid
from pathlib import Path

from fastapi import HTTPException
from PIL import Image
from sqlalchemy import or_, select, text, update

from models.game import Game

logger = logging.getLogger(__name__)
EXTENSIONS = {"JPEG": ".jpg", "PNG": ".png", "GIF": ".gif", "WEBP": ".webp"}


def _publish(directory, game_id, content):
    try:
        with Image.open(io.BytesIO(content)) as image:
            ext = EXTENSIONS.get(image.format)
            if not ext or image.width * image.height > 20_000_000:
                raise ValueError()
            image.verify()
        with Image.open(io.BytesIO(content)) as image:
            pixels = 0
            for frame in range(getattr(image, "n_frames", 1)):
                image.seek(frame)
                pixels += image.width * image.height
                if pixels > 50_000_000:
                    raise ValueError()
                image.load()
    except (ValueError, OSError, SyntaxError, Image.DecompressionBombError):
        raise HTTPException(400, "图片损坏、格式不支持或像素过大") from None
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"{game_id}_{uuid.uuid4().hex}{ext}"
    with tempfile.TemporaryDirectory(dir=directory, prefix=".image-") as staging:
        pending = Path(staging) / "image"
        pending.write_bytes(content)
        pending.replace(path)
    return str(path)


async def _prune_unreferenced(session, game_id, paths, directories):
    for key, previous in paths.items():
        if not previous:
            continue
        path = Path(previous)
        try:
            if path.parent.resolve() != directories[key].resolve() or path.is_symlink():
                continue
            await session.execute(text("BEGIN IMMEDIATE"))
            referenced = await session.scalar(select(Game.id).where(or_(Game.cover_path == previous, Game.bg_path == previous)).limit(1))
            if referenced is None:
                path.unlink(missing_ok=True)
        except Exception as exc:
            logger.warning("Game image cleanup failed: game=%s error=%s", game_id, type(exc).__name__)
        finally:
            await session.rollback()


async def replace_game_images(session, game, config, changes, values=None):
    directories = {"cover_path": config.covers_path, "bg_path": config.backgrounds_path}
    old = {key: getattr(game, key) for key in changes}
    game_id = game.id
    new = {}
    try:
        for key, content in changes.items():
            new[key] = None
            if content is not None:
                worker = asyncio.create_task(asyncio.to_thread(_publish, directories[key], game_id, content))
                try:
                    new[key] = await asyncio.shield(worker)
                except asyncio.CancelledError:
                    new[key] = await worker
                    raise
        conditions = [getattr(Game, key).is_(None) if path is None else getattr(Game, key) == path for key, path in old.items()]
        if values:
            conditions.extend([Game.updated_at == game.updated_at, Game.is_deleted.is_(False), Game.merged_into_id.is_(None)])
        result = await session.execute(update(Game).where(Game.id == game_id, Game.metadata_locked.is_(False), *conditions)
                                       .values(**(values or {}), **new))
        if not result.rowcount:
            raise HTTPException(409, "条目或图片已变更，请刷新后重试")
        await session.commit()
    except BaseException:
        await session.rollback()
        await _prune_unreferenced(session, game_id, new, directories)
        raise
    await _prune_unreferenced(session, game_id, old, directories)
    return new
