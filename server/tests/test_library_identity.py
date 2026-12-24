import tempfile
import unittest
import sqlite3
import zipfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from sqlalchemy import select
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

import database
from api.download import _get_game_and_version, _manager_install_checksum
from api.games import _library_relative_path, get_game, merge_games
from cli import library_repair
from services import backup
from services.backup import export as backup_export
from services.backup import library as backup_library
from services.backup import restore as backup_restore
from services.backup import journal
from cli.common import CliError
from config import Config
from models.game import Game, GameVersion
from models.agent import AgentJob, AgentResult
from models.root_directory import RootDirectory
from services.importer import import_from_root
from services.library_identity import matches_source_titles, reconcile_library
from services.library_repair import repair_plan, preview_id, apply_plan
from services.scraper.base import ScraperResult
from services.scanner import ArchiveFile, CompanyFolder, GameFolder, ScanResult


class LibraryIdentityTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.cfg = Config(data_path=tmp.name)
        self.engine = create_async_engine(self.cfg.database_url)
        self.addAsyncCleanup(self.engine.dispose)
        self.sessions = async_sessionmaker(self.engine, expire_on_commit=False)
        p = patch.object(database, '_engine', self.engine)
        p.start()
        self.addCleanup(p.stop)
        await database.create_tables()
        async with self.sessions.begin() as session:
            session.add_all([RootDirectory(id=1, path='/lib'), RootDirectory(id=2, path='/other')])

    def row(self, key, path, filename, **changes):
        fields = dict(id=key, root_id=1, name='作品2', developer='Studio', release_date='2020-01-01',
                      nextmoe_id='42', vndb_id='v5', folder_path=path)
        fields.update(changes)
        game = Game(**fields)
        file = path if path.endswith(filename) else f'{path}/{filename}'
        game.versions = [GameVersion(id=key+100, platform='PC', filename=filename, file_path=file, source_path=file)]
        return game

    async def test_migration_rescan_backup_and_old_download_ownership(self):
        path = '/lib/会社/作品2'
        async with self.sessions.begin() as s:
            s.add_all([self.row(1, path+'/作品2.rar', '作品2.rar'), self.row(2, path, '作品2 安卓直装版1.0.apk')])
        async with self.engine.begin() as conn:
            await conn.exec_driver_sql('DROP INDEX ix_games_merged_into_id')
            await conn.exec_driver_sql('ALTER TABLE games DROP COLUMN merged_into_id')
        await database.create_tables()
        await database.create_tables()
        async with self.sessions() as s:
            snapshot = ScanResult('/lib', [CompanyFolder('会社', '/lib/会社', [GameFolder('作品2', path, [
                ArchiveFile('作品2.rar', path+'/作品2.rar', 16),
                ArchiveFile('作品2 安卓直装版1.0.apk', path+'/作品2 安卓直装版1.0.apk', 12)])])])
            for _ in range(2):
                result = await import_from_root(1, self.cfg, s, scan_override=snapshot)
                self.assertEqual(result['total_games'], 1)
            detail = await get_game(2, session=s)
            self.assertEqual(detail.id, 1)
            self.assertCountEqual([(v.id, v.library_relative_path) for v in detail.versions], [
                (101, '会社/作品2/作品2.rar'), (102, '会社/作品2/作品2 安卓直装版1.0.apk')])
            self.assertEqual((await _get_game_and_version(2, 102, s))[1].id, 102)
            library = await backup_export._export_library(s)
            self.assertEqual(library['games'][1]['merged_into_key'], library['games'][0]['key'])
            backup.normalise_payload({'library': library})
            await backup_restore._clear_selected(s, wants_patch=False, wants_library=True, wipe_accounts=False)
            await backup_library.import_library(self.cfg, s, library, replace=True, source_map={}, available_media={k:set() for k in backup.MEDIA_KINDS}, overwrite_media=False)
            await s.commit()
        async with self.sessions() as s:
            alias = await s.scalar(select(Game).where(Game.folder_path == path))
            main = await s.get(Game, alias.merged_into_id)
            self.assertEqual(main.folder_path, path+'/作品2.rar')
            self.assertEqual(len((await get_game(alias.id, session=s)).versions), 2)

    async def test_never_merge_on_title_alone_conflicting_editions_or_locks(self):
        async with self.sessions.begin() as s:
            s.add_all([self.row(1, '/lib/a/作品2.zip', '作品2.zip'),
                       self.row(2, '/lib/a/作品2+', '作品2+.rar'),
                       self.row(3, '/lib/b/作品2.zip', '作品2.zip', steam_id='3', developer='Other'),
                       self.row(4, '/lib/c/作品2.zip', '作品2.zip', vndb_id='v6'),
                       self.row(5, '/lib/d/作品2.zip', '作品2.zip', metadata_locked=True),
                       self.row(6, '/other/作品2.rar', '作品2.rar', root_id=2),
                       self.row(7, '/lib/manual', '作品2.rar', entry_source='manual'),
                       self.row(8, '/lib/e', '作品2.zip', nextmoe_id=None, vndb_id=None),
                       self.row(9, '/lib/f', '作品2.zip', name_locked=True)])
            await reconcile_library(s, [1,2])
            self.assertEqual(len((await s.scalars(select(Game.id).where(Game.is_deleted.is_(False)))).all()), 9)

    async def test_regular_folder_scan_reuses_its_existing_agent_archive(self):
        path = '/lib/会社/作品2'
        async with self.sessions.begin() as s:
            s.add(self.row(1, path+'/作品2.rar', '作品2.rar'))
        async with self.sessions() as s:
            group = GameFolder('作品2', path, [ArchiveFile(name, f'{path}/{name}', 12)
                                            for name in ('作品2.rar', '作品2 安卓直装版1.0.apk')])
            await import_from_root(1, self.cfg, s, scan_override=ScanResult('/lib', [CompanyFolder('会社', '/lib/会社', [group])]))
            self.assertEqual((await s.scalars(select(Game.id))).all(), [1])
            self.assertEqual(len((await get_game(1, session=s)).versions), 2)

    async def test_owned_mismatched_locked_and_split_archives_never_create_directory_cards(self):
        path = '/lib/会社/unknown'
        async with self.sessions.begin() as s:
            s.add_all([self.row(1, path+'/unrelated.rar', 'unrelated.rar', name_locked=True),
                       self.row(2, path+'/another.zip', 'another.zip', nextmoe_id='124')])
        group = GameFolder('unknown', path, [ArchiveFile(name, f'{path}/{name}', 12)
                                            for name in ('unrelated.rar', 'another.zip')])
        snapshot = ScanResult('/lib', [CompanyFolder('会社', '/lib/会社', [group])])
        async with self.sessions() as s:
            for _ in range(2):
                stats = await import_from_root(1, self.cfg, s, scan_override=snapshot)
                self.assertEqual((stats['total_games'], stats['new_games']), (2, 0))
            group.archives.append(ArchiveFile('new.zip', path+'/new.zip', 10))
            for _ in range(2):
                stats = await import_from_root(1, self.cfg, s, scan_override=snapshot)
                self.assertEqual(stats['total_games'], 3)
                self.assertIsNone(await s.scalar(select(Game.id).where(Game.folder_path == path)))
            self.assertEqual((await s.get(GameVersion, 101)).game_id, 1)
            self.assertEqual((await s.get(GameVersion, 102)).game_id, 2)
            self.assertEqual(len((await s.scalars(select(GameVersion))).all()), 3)

    async def test_complete_scan_expires_only_removed_versions_and_same_size_checksums(self):
        directory = Path(self.cfg.data_path) / 'library'
        game = directory / 'Studio' / 'Game'
        game.mkdir(parents=True)
        archive = game / 'Game.zip'
        archive.write_bytes(b'old')
        other = game / 'Game.rar'
        other.touch()
        async with self.sessions() as s:
            root = RootDirectory(path=str(directory))
            s.add(root)
            await s.commit()
            await import_from_root(root.id, self.cfg, s)
            first = await s.scalar(select(GameVersion).where(GameVersion.filename == 'Game.zip'))
            first.checksum, first.checksum_algo = 'a' * 64, 'sha256'
            await s.commit()
            self.assertEqual(await _manager_install_checksum(first, s, 'test'), 'a' * 64)
            replacement = directory / 'replacement'
            replacement.write_bytes(b'new')
            replacement.replace(archive)
            detail = await get_game(first.game_id, session=s)
            self.assertIsNone(next(v for v in detail.versions if v.id == first.id).checksum)
            self.assertIsNone(await _manager_install_checksum(first, s, 'test'))
            first.checksum, first.checksum_algo = 'b' * 64, 'sha256'
            await s.commit()
            other.unlink()
            await import_from_root(root.id, self.cfg, s, scan_override=ScanResult(str(directory)), preserve_unseen=True)
            self.assertEqual(len((await s.scalars(select(GameVersion))).all()), 2)
            stats = await import_from_root(root.id, self.cfg, s)
            self.assertEqual(stats['removed_versions'], 1)
            self.assertEqual((await s.scalars(select(GameVersion.id))).all(), [first.id])
            self.assertIsNone(first.checksum)
            self.assertEqual(archive.read_bytes(), b'new')

    async def test_cached_openlist_inventory_retains_assigned_files_and_uses_live_hash(self):
        async with self.sessions() as s:
            root = RootDirectory(path='openlist://7/lib', source_id=7, source_type='openlist', source_path='/lib')
            s.add(root)
            await s.flush()
            game = Game(root_id=root.id, folder_path=root.path + '/title', name='title')
            s.add(game)
            await s.flush()
            for name in ('a.zip', 'b.zip'):
                s.add(GameVersion(game_id=game.id, filename=name, platform='PC', file_size=1024,
                    source_type='openlist', source_id=7, file_path=f'{game.folder_path}/{name}',
                    source_path='/lib/title/' + name, source_revision='old', checksum='a' * 64, checksum_algo='sha256'))
            await s.commit()
            a = await s.scalar(select(GameVersion).where(GameVersion.filename == 'a.zip'))
            with patch('api.download._openlist_file_info', return_value={'sha256':'b' * 64}):
                self.assertEqual(await _manager_install_checksum(a, s, 'fixture'), 'b' * 64)
            files = [dict(archive=True, path=a.source_path, size=1024, modified='replaced')]
            stats = await import_from_root(root.id, self.cfg, s, scan_override=ScanResult('/lib'),
                                           inventory=files, preserve_unseen=True)
            self.assertEqual(stats['removed_versions'], 1)
            self.assertEqual((await s.scalars(select(GameVersion.id))).all(), [a.id])
            self.assertIsNone(a.checksum)
            self.assertFalse(game.is_deleted)

    async def test_cli_preview_requires_unchanged_evidence_and_backups_before_atomic_merge(self):
        path = '/lib/会社/作品2'
        cover = self.cfg.covers_path / 'fixture.jpg'
        cover.write_bytes(b'original')
        async with self.sessions.begin() as s:
            owner = self.row(1, path+'/作品2.zip', '作品2.zip')
            duplicate = self.row(2, path, 'unused', cover_path=str(cover), description='saved')
            duplicate.versions = []
            loose = self.row(3, '/lib/会社/loose', 'unused', name='Other')
            loose.versions = []
            s.add_all([owner, duplicate, loose, self.row(4, '/lib/会社/loose/作品2.rar', '作品2.rar', name_locked=True),
                       AgentJob(id=1, kind='game', calls=7, status='completed'),
                       AgentResult(job_id=1, key='会社/作品2', status='identified', summary='Archive', fingerprint='',
                                   data={'root_id':'1', 'groups': [{'directory_only': False}]}),
                       AgentResult(job_id=1, key='会社/loose', status='identified', summary='EXE', fingerprint='',
                                   data={'groups': [{'directory_only': True}]})])
        async with self.sessions() as s:
            plan = await repair_plan(s)
            self.assertEqual([item.row.id for item in plan if item.safe], [2])
            stamp = preview_id(plan)
        async def abort_after_merge(session, rows):
            await apply_plan(session, rows)
            raise RuntimeError('rollback')
        with patch.object(library_repair, 'load_config', return_value=self.cfg), \
             patch.object(library_repair, 'load_environment_file'), patch.object(library_repair, 'echo') as output, \
             patch.object(database, 'init_database'), patch.object(database, '_session_factory', self.sessions):
            await library_repair.cmd_repair(SimpleNamespace(apply=None))
            self.assertIn(stamp, output.call_args.args[0])
            with self.assertRaises(CliError):
                await library_repair.cmd_repair(SimpleNamespace(apply='stale'))
            with patch.object(journal, 'snapshot_database', side_effect=OSError()), self.assertRaises(CliError):
                await library_repair.cmd_repair(SimpleNamespace(apply=stamp))
            with patch.object(library_repair, 'apply_plan', side_effect=abort_after_merge), self.assertRaises(RuntimeError):
                await library_repair.cmd_repair(SimpleNamespace(apply=stamp))
            async with self.sessions() as s:
                self.assertIsNone((await s.get(Game, 2)).merged_into_id)
            await library_repair.cmd_repair(SimpleNamespace(apply=stamp))
            with self.assertRaises(CliError):
                await library_repair.cmd_repair(SimpleNamespace(apply=stamp))
        archive = next((backup.backups_root(self.cfg) / 'library-repair').glob('*.zip'))
        with zipfile.ZipFile(archive) as z:
            self.assertEqual(z.read('covers/fixture.jpg'), b'original')
            with sqlite3.connect(z.extract('sena_repo.db', archive.parent)) as snapshot:
                self.assertIsNone(snapshot.execute('select merged_into_id from games where id=2').fetchone()[0])
        async with self.sessions() as s:
            self.assertEqual((await get_game(2, session=s)).description, 'saved')
            self.assertEqual((await _get_game_and_version(2, 101, s))[0].id, 1)
            self.assertEqual((await s.get(AgentJob, 1)).calls, 7)
            self.assertFalse((await s.get(Game, 3)).is_deleted)
            self.assertEqual(await repair_plan(s), [])

    async def test_admin_confirmed_merge_preserves_both_source_locations_on_next_scan(self):
        first = '/lib/Studio/Game.rar'
        second = '/lib/Other/Unknown.zip'
        async with self.sessions.begin() as s:
            s.add_all([self.row(1, first, 'Game.rar'), self.row(2, second, 'Unknown.zip', developer='Other')])
        async with self.sessions() as s:
            await reconcile_library(s, [1])
            self.assertEqual(len((await s.scalars(select(Game.id).where(Game.is_deleted.is_(False)))).all()), 2)
            await merge_games(2, 1, user=SimpleNamespace(id=1), session=s)
            # Even if the primary archive disappears, a scanned secondary path still owns a version.
            group = GameFolder('Unknown', second, [ArchiveFile('Unknown.zip',second,12)])
            await import_from_root(1, self.cfg, s, scan_override=ScanResult('/lib',[CompanyFolder('Other','/lib/Other',[group])]))
            self.assertEqual((await s.scalars(select(Game.id).where(Game.is_deleted.is_(False)))).all(), [1])
            self.assertEqual((await _get_game_and_version(2,102,s))[1].file_path, second)

    def test_relative_path_uses_version_source_and_library_boundary(self):
        root = SimpleNamespace(source_type='openlist', source_id=3, source_path='/disk/lib', path='openlist://3/disk/lib')
        version = SimpleNamespace(source_type='openlist', source_id=3, source_path='/disk/lib/Escu_de/Game.zip', filename='Game.zip')
        self.assertEqual(_library_relative_path(root,version), 'Escu_de/Game.zip')
        version.source_path = '/disk/library/Game.zip'
        self.assertIsNone(_library_relative_path(root,version))
        version.source_path = '/disk/lib/../Game.zip'
        self.assertIsNone(_library_relative_path(root,version))
        version.source_id = 4
        self.assertIsNone(_library_relative_path(root,version))
        root.source_type = version.source_type = 'local'
        root.source_id = version.source_id = None
        root.path = r'D:\Library'
        version.source_path = r'D:\Library\Studio\Game.zip'
        self.assertEqual(_library_relative_path(root,version), 'Studio/Game.zip')

    def test_discovery_cannot_claim_an_unrelated_loose_archive(self):
        files = [{'relative':'Escu_de/Amairo Chocolata 3.zip'}]
        self.assertFalse(matches_source_titles(files, ScraperResult(title='在月之彼岸邂逅')))
        self.assertFalse(matches_source_titles(files, ScraperResult(title='Amairo Chocolata')))
        self.assertTrue(matches_source_titles(files, ScraperResult(title='巧可甜恋3', aliases=['Amairo Chocolata 3'])))
