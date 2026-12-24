import asyncio
import io
import json
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

from fastapi import HTTPException, UploadFile
from PIL import Image
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

import config
import database
from api import scraper, steam_patch
from models.game import Game
from models.user import User
from services.patch_index import load_existing, publish_scan_index
from services.file_source import SourceUnavailable


class ManualImageTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.cfg = config.Config(data_path=tmp.name)
        engine = create_async_engine(self.cfg.database_url)
        self.addAsyncCleanup(engine.dispose)
        async with engine.begin() as conn:
            await conn.run_sync(database.Base.metadata.create_all)
        self.sessions = async_sessionmaker(engine, expire_on_commit=False)
        p = patch.object(scraper, 'load_config', return_value=self.cfg)
        p.start()
        self.addCleanup(p.stop)
        self.old = self.cfg.covers_path / 'original.png'
        Image.new('RGB', (4, 4)).save(self.old)
        self.bg = self.cfg.backgrounds_path / 'original.png'
        self.bg.write_bytes(self.old.read_bytes())
        async with self.sessions.begin() as s:
            s.add(Game(id=1, name='fixture', root_id=0, folder_path='fixture', cover_path=str(self.old), bg_path=str(self.bg)))

    async def test_broken_image_disk_and_database_failures_preserve_previous_files(self):
        admin = User(id=1)
        for fn, file, field in [(scraper.upload_game_cover, self.old, 'cover_path'),
                                (scraper.upload_game_background, self.bg, 'bg_path')]:
            for failure in ('invalid', 'disk', 'commit'):
                async with self.sessions() as session:
                    upload = UploadFile(io.BytesIO(b'broken' if failure == 'invalid' else file.read_bytes()), filename='ok.png')
                    with self.assertRaises((HTTPException, OSError)):
                        if failure == 'disk':
                            with patch.object(Path, 'write_bytes', side_effect=OSError('full')):
                                await fn(1, upload, session, admin)
                        elif failure == 'commit':
                            with patch.object(session, 'commit', new=AsyncMock(side_effect=OSError('failed commit'))):
                                await fn(1, upload, session, admin)
                        else:
                            await fn(1, upload, session, admin)
                async with self.sessions() as check:
                    self.assertEqual(getattr(await check.get(Game, 1), field), str(file))
                self.assertEqual(list(file.parent.iterdir()), [file])

    async def test_stale_editor_cannot_remove_new_cover_or_shared_old_image(self):
        from services.game_images import replace_game_images
        data = self.old.read_bytes()
        async with self.sessions.begin() as s:
            s.add(Game(id=2, root_id=0, name='second', folder_path='second', cover_path=str(self.old)))
        async with self.sessions() as a, self.sessions() as b:
            stale = await a.get(Game, 1)
            fresh = await b.get(Game, 1)
            saved = await replace_game_images(b, fresh, self.cfg, {'cover_path': data})
            with self.assertRaises(HTTPException) as conflict:
                await replace_game_images(a, stale, self.cfg, {'cover_path': data})
        self.assertEqual(conflict.exception.status_code, 409)
        self.assertTrue(self.old.is_file())
        self.assertEqual(Path(saved['cover_path']).read_bytes(), data)


class PatchMergeTests(unittest.IsolatedAsyncioTestCase):
    async def test_batch_rescrape_does_not_undo_concurrent_changes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / 'patches.json'
            rows = [{'file': f'{k}.zip', 'label': 'original'} for k in ('edit', 'lock', 'remove', 'keep')]
            path.write_text(json.dumps({'patches': rows}))
            started, resume = threading.Event(), threading.Event()
            def match(_):
                started.set()
                if not resume.wait(4):
                    raise TimeoutError()
                return '123'
            with (patch.object(steam_patch, 'get_patch_index_dir', return_value=root),
                  patch.object(steam_patch, 'nextmoe_mode_enabled', return_value=False),
                  patch('services.patch_discovery.search_steam_app_id', side_effect=match),
                  patch('services.patch_discovery.fetch_game_name', return_value='result')):
                job = asyncio.create_task(steam_patch._rescrape_all_patches())
                self.assertTrue(await asyncio.to_thread(started.wait, 3))
                steam_patch.update_patch_record(root, 'edit.zip', {'label': 'mine'})
                steam_patch.update_patch_record(root, 'lock.zip', {'locked': True})
                before = load_existing(path)
                publish_scan_index(path, {'patches': [r for r in before['patches'] if r['file'] != 'remove.zip']}, expected=before)
                resume.set()
                result = await job
            self.assertEqual(result['updated'], 1)
            by_file = {r['file']: r for r in load_existing(path)['patches']}
            self.assertEqual(by_file['edit.zip']['label'], 'mine')
            self.assertTrue(by_file['lock.zip']['locked'])
            self.assertNotIn('remove.zip', by_file)
            self.assertEqual(by_file['keep.zip']['game_name'], 'result')
            with self.assertRaises(SourceUnavailable):
                publish_scan_index(path, {'patches': rows}, expected=before)
