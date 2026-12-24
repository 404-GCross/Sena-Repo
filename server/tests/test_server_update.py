import asyncio
import json
import os
import socket
import sqlite3
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import httpx
from fastapi import FastAPI, HTTPException, Request

import updater
from api import auth, server_update as api
from cli import update_access
from cli.common import CliError
from services.host_install import read_version_metadata
from models.user import User, UserSession
from services import server_update as updates
from utils.process_lock import process_lock


class ServerUpdateTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = root = Path(temp.name)
        self.data = data = root / 'data'
        data.mkdir()
        (root / 'server').mkdir()
        (root / 'server/revision').write_text('old')
        (root / 'server/config.yaml').write_text('config')
        (data / 'covers').mkdir()
        (data / 'covers/art.jpg').write_bytes(b'cover')
        (data / 'scraper_config.json').write_text('{}')
        self.env = root / 'sena.env'
        self.env.write_text('SENA_VERSION=dev-aaaaaaa\nSENA_PORT=30000\n')
        for file in ('install.sh', 'uninstall.sh'):
            (root / file).write_text('old script')
        self.old, self.new = 'a' * 40, 'b' * 40
        (root / '.version').write_text(
            f'SOURCE_SHA={self.old}\nSOURCE_URL={updates.SOURCE}\nSOURCE_REF=main\nSOURCE_CHANNEL=dev\n')
        self.request = updates.LocalRequest(channel='beta', target_version='v1.0.0-beta.8',
            current_sha=self.old, target_sha=self.new, actor=1, session=22)
        self.target = {'version': self.request.target_version, 'sha': self.new, 'channel': 'beta',
                       'date': '2026-12-24', 'notes': 'update', 'blocked': ''}
        self.db = sqlite3.connect(data / 'sena_repo.db')
        self.addCleanup(self.db.close)
        self.db.executescript('''
            CREATE TABLE users(id INTEGER PRIMARY KEY, username, password_hash, salt, password_set,
                               created_at, role, status);
            INSERT INTO users VALUES (1, 'host', 'old', 'salt', 1, '2025', 'admin', 'active');
            INSERT INTO users VALUES (2, 'peer', 'other', 'salt', 1, '2025', 'admin', 'active');
            INSERT INTO users VALUES (3, 'guest', 'unused', 'salt', 1, '2025', 'user', 'active');
            CREATE TABLE user_oauth_bindings(user_id, provider, subject, oauth_user_id);
            CREATE TABLE user_sessions(id INTEGER, user_id INTEGER, expires_at, revoked_at);
            INSERT INTO user_sessions VALUES (22, 1, '2099-01-01', NULL);
            CREATE TABLE agent_jobs(status);
            CREATE TABLE scrape_jobs(status);
        ''')
        self.db.row_factory = sqlite3.Row
        (root / '.update-access.json').write_text(json.dumps({'1': updates.identity(self.db, 1)}))
        for p in (patch.dict(os.environ, SENA_INSTALL_ROOT=str(root), SENA_VERSION='dev-aaaaaaa'),
                  patch.object(api, 'load_config', return_value=SimpleNamespace(data_path=str(data))),
                  patch.object(updates, 'deployment', return_value='systemd')):
            p.start()
            self.addCleanup(p.stop)

    def execute(self, ack=lambda _: None):
        return updater.execute(self.request, self.data, ack, env=self.env)

    def install(self, interactive=False):
        (self.root / 'server/updater.py').touch()
        with patch.object(update_access, 'in_docker', return_value=False), \
             patch('os.geteuid', return_value=0), patch.object(update_access, 'provision') as provision:
            update_access.install_access(self.data, interactive=interactive)
            provision.assert_called_once_with(self.root)

    def test_install_authorizes_only_the_existing_active_admin_once(self):
        (self.root / updates.ACCESS_FILE).unlink()
        self.db.execute("UPDATE users SET status='pending' WHERE id=2")
        self.db.commit()
        self.install()
        self.assertTrue(updates.authorized(self.db, 1, 22))
        self.db.execute("UPDATE users SET status='active' WHERE id=2")
        self.db.commit()
        with patch.object(update_access, '_choose_admin', side_effect=AssertionError('must preserve grants')):
            self.install(interactive=True)
        self.assertFalse(updates.authorized(self.db, 2))
        self.db.execute("UPDATE users SET password_hash='reset' WHERE id=1")
        self.db.commit()
        self.install()
        self.assertFalse(updates.authorized(self.db, 1))

    def test_multiple_admins_require_choice_even_if_one_is_later_disabled(self):
        (self.root / updates.ACCESS_FILE).unlink()
        self.install()
        self.assertEqual(updates.read_record(updates.ACCESS_FILE), update_access.PENDING_CHOICE)
        self.db.execute("UPDATE users SET status='pending' WHERE id=1")
        self.db.commit()
        self.install()
        self.assertFalse(updates.authorized(self.db, 2))
        with patch.object(update_access, '_choose_admin', return_value=2) as choose:
            self.install(interactive=True)
            choose.assert_called_once()
        self.assertTrue(updates.authorized(self.db, 2))
        self.assertFalse(updates.authorized(self.db, 1))

    def test_last_revocation_survives_reinstallation_and_setup_signals(self):
        self.db.execute('DELETE FROM users WHERE id=2')
        self.db.commit()
        with patch.object(update_access, 'load_config', return_value=SimpleNamespace(data_path=str(self.data))), \
             patch.object(update_access, 'in_docker', return_value=False), patch('os.geteuid', return_value=0):
            update_access.cmd_access(SimpleNamespace(action='revoke', username='host'))
        self.install()
        self.assertEqual(update_access.finish_initial_access(self.data), 'preserved')
        self.assertFalse(updates.authorized(self.db, 1))
        self.assertEqual((self.root / updates.ACCESS_FILE).read_text(), '{}')

    async def test_legacy_installer_enrolls_after_recording_successful_upgrade(self):
        (self.root / updates.ACCESS_FILE).unlink()
        (self.root / 'server.prev').mkdir()
        (self.root / 'server.prev/main.py').touch()
        (self.root / 'server/updater.py').touch()
        self.db.execute('DELETE FROM users WHERE id=2')
        self.db.commit()

        async def installed(_):
            self.assertFalse(updates.authorized(self.db, 1))
            (self.root / '.version').write_text(f'SOURCE_REF=main\nSOURCE_SHA={self.new}\n')

        with patch.dict(os.environ, INVOCATION_ID='fixture', SENA_VERSION='dev-bbbbbbb'), \
             patch.object(update_access, '__file__', str(self.root / 'server/cli/update_access.py')), \
             patch.object(update_access, 'in_docker', return_value=False), patch('os.geteuid', return_value=0), \
             patch.object(update_access, 'provision'), patch.object(asyncio, 'sleep', installed):
            await update_access.enroll_legacy_upgrade(self.data)
        self.assertTrue(updates.authorized(self.db, 1))

    async def test_socket_signal_is_one_shot_and_cannot_select_an_account(self):
        self.db.execute('DELETE FROM users WHERE role=\'admin\'')
        self.db.commit()
        (self.root / updates.ACCESS_FILE).unlink()
        self.install()
        self.assertEqual(updates.read_record(updates.ACCESS_FILE), updates.PENDING_FIRST)
        self.db.execute("INSERT INTO users VALUES (4,'first','hash','salt',1,'2026','admin','active')")
        self.db.commit()
        path = self.root / 'test.sock'
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener, \
             patch.object(updates, 'SOCKET', path), patch.object(updates, 'in_docker', return_value=False):
            listener.bind(str(path))
            listener.listen()
            listener.settimeout(5)
            await asyncio.gather(asyncio.to_thread(updater.serve, listener, self.data),
                                 asyncio.to_thread(updates.notify_initial_admin))
        self.assertTrue(updates.authorized(self.db, 4))
        self.db.execute("UPDATE users SET role='admin' WHERE id=3")
        self.db.commit()
        self.assertEqual(update_access.finish_initial_access(self.data), 'preserved')
        self.assertFalse(updates.authorized(self.db, 3))

    def test_authorization_is_local_and_tied_to_credential_identity(self):
        with patch.object(update_access, 'load_config', return_value=SimpleNamespace(data_path=str(self.data))), \
             patch.object(update_access, 'in_docker', return_value=False), patch('os.geteuid', return_value=0), \
             patch.object(update_access, 'provision') as provision:
            def access(action, username):
                return update_access.cmd_access(SimpleNamespace(action=action, username=username))
            access('revoke', 'host')
            self.assertFalse(updates.authorized(self.db, 1))
            with self.assertRaises(CliError):
                access('grant', 'guest')
            access('grant', 'peer')
            provision.assert_called_once()
            self.assertTrue(updates.authorized(self.db, 2))
            self.db.execute("UPDATE users SET password_hash='reset' WHERE id=2")
            self.assertFalse(updates.authorized(self.db, 2))
            access('grant', 'peer')
            self.db.execute("INSERT INTO user_oauth_bindings VALUES (2, 'provider', 'subject', 42)")
            self.assertFalse(updates.authorized(self.db, 2))

    async def test_api_requires_grant_and_binds_only_confirmed_release_to_session(self):
        app = FastAPI()
        app.add_middleware(api.MaintenanceGate)
        app.include_router(api.router)

        async def current(request: Request):
            if not actor:
                raise HTTPException(401, 'login')
            request.state.auth_session = UserSession(id=22, user_id=actor, expires_at=datetime.utcnow()+timedelta(days=1))
            return User(id=actor, role='user' if actor == 3 else 'admin', status='active')

        app.dependency_overrides[auth.get_current_user] = current
        body = self.request.model_dump(exclude={'actor', 'session'})
        with patch.object(updates, 'preview', return_value=self.target), patch.object(api, 'submit', return_value={'id':'aa'}) as submit:
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url='http://test/api/server-update/') as client:
                for actor, expected in [(0,401),(3,403),(2,403)]:
                    for path in ('status', 'check'):
                        self.assertEqual((await client.get(path)).status_code, expected)
                    self.assertEqual((await client.post('start',json=body)).status_code,expected)
                actor = 1
                self.assertEqual((await client.get('check?channel=other')).status_code,422)
                self.assertEqual((await client.get('check?channel=beta')).json()['target'],self.target)
                for bad in ({'ref':'main'}, {'channel':'main'}, {'actor':2}, {'repo_url':'https://example.org'}):
                    self.assertEqual((await client.post('start',json={**body,**bad})).status_code,422)
                self.assertEqual((await client.post('start',json={**body,'target_sha':'f'*40})).status_code,409)
                with process_lock(self.root/'.update-gate'):
                    self.assertEqual((await client.post('start',json=body)).status_code,409)
                    self.assertEqual((await client.post('/api/games')).status_code,503)
                    self.assertEqual((await client.get('status')).status_code,200)
                with patch.object(updates,'deployment',return_value='docker'):
                    self.assertEqual((await client.get('status')).json()['deployment'],'docker')
                    self.assertEqual((await client.post('start',json=body)).status_code,409)
                submit.assert_not_called()
                self.assertEqual((await client.post('start',json=body)).status_code,202)
                submit.assert_called_once_with(self.request)

    def test_worker_rejects_busy_jobs_revoked_sessions_and_replaced_release(self):
        for table in ('agent_jobs','scrape_jobs'):
            self.db.execute(f"INSERT INTO {table} VALUES ('RUNNING')")
            self.db.commit()
            with self.assertRaisesRegex(updates.UpdateError,'扫描'):
                self.execute()
            self.db.execute(f'DELETE FROM {table}')
            self.db.commit()
        for lock in ('.restore.lock','.scan.lock'):
            with process_lock(self.data/lock), self.assertRaises(updates.UpdateError):
                self.execute()
        with updates.write_lease() as idle:
            self.assertTrue(idle)
            with self.assertRaises(updates.UpdateError):
                self.execute()
        with patch.object(updates,'resolve_release',return_value={**self.target,'sha':'c'*40}), patch.object(updater,'control') as ctl:
            self.assertEqual(self.execute()['status'],'failed')
            self.assertFalse((self.root / 'update-backups').exists())
            ctl.assert_not_called()
        self.db.execute("UPDATE user_sessions SET revoked_at=datetime('now')")
        self.db.commit()
        with self.assertRaisesRegex(updates.UpdateError,'授权'):
            self.execute()

    def _stage(self, root, data, source):
        new = root / 'server.next'
        new.mkdir()
        (new / 'VERSION').write_text('1.0.0')
        for file in ('install.sh', 'uninstall.sh', 'revision'):
            (new/file).write_text('new')

    def test_download_failure_keeps_writes_open_and_creates_no_snapshot(self):
        def fail_download(directory, sha, report):
            report(dict(source='mirror', attempt=2, attempts=2, action='objects', done=4, total=10,
                        retry='官方源：连续 10 秒无传输进展'))
            self.assertEqual(updates.latest_task()['status'], 'running')
            with updates.write_lease() as idle, process_lock(self.data / '.scan.lock') as scan_idle:
                self.assertTrue(idle and scan_idle)
            with self.assertRaises(updates.UpdateError):
                self.execute()
            raise updates.UpdateError('下载超时')

        with patch.object(updates, 'resolve_release', return_value=self.target), \
             patch.object(updater, 'fetch', side_effect=fail_download), patch.object(updater, 'control') as control:
            result = self.execute()
        self.assertEqual((result['status'], result['stage_index'], result['message']), ('failed', 2, '下载超时'))
        self.assertEqual(result['detail']['done'], 4)
        self.assertIn('官方源', result['detail']['retry'])
        self.assertFalse((self.root / 'update-backups').exists())
        control.assert_not_called()

    def test_job_started_during_preparation_prevents_backup_and_service_switch(self):
        def prepare(*args):
            with updates.write_lease() as idle:
                self.assertTrue(idle)
                self.db.execute("INSERT INTO agent_jobs VALUES ('running')")
                self.db.commit()

        with patch.object(updates, 'resolve_release', return_value=self.target), \
             patch.object(updater, 'fetch', return_value=self.root), patch.object(updater, 'prepare', prepare), \
             patch.object(updater, 'control') as ctl:
            result = self.execute()
        self.assertEqual(result['status'], 'failed')
        self.assertIn('扫描', result['message'])
        self.assertFalse((self.root / 'update-backups').exists())
        ctl.assert_not_called()

    def _install(self, check):
        accepted = []
        with patch.object(updates, 'resolve_release', return_value=self.target), \
             patch.object(updater, 'fetch', return_value=self.root), patch.object(updater, 'prepare', self._stage), \
             patch.object(updater, 'control'), patch.object(updater, 'wait_ready', side_effect=check):
            task = self.execute(accepted.append)
        self.assertEqual(accepted[0]['status'],'running')
        self.assertEqual(accepted[0]['id'],task['id'])
        self.assertEqual(updates.latest_task(),task)
        backup=self.root/'update-backups'/task['id']
        self.assertEqual((backup/'data/covers/art.jpg').read_bytes(),b'cover')
        self.assertEqual(backup.stat().st_mode & 0o077,0)
        return task

    def test_switch_persists_channel_only_after_health_check(self):
        def check(version):
            self.assertEqual(version,self.request.target_version)
            self.assertEqual(updates.installed(),(self.old,'dev'))
            self.assertEqual(updates.latest_task()['stage'],'verify')

        self.assertEqual(self._install(check)['status'],'success')
        self.assertEqual(updates.installed(),(self.new,'beta'))
        self.assertEqual((self.root/'server/revision').read_text(),'new')
        self.assertIn('SENA_PORT=30000',self.env.read_text())
        self.assertIn('SENA_VERSION=v1.0.0-beta.8',self.env.read_text())

    def test_failed_health_restores_database_configuration_and_code(self):
        def check(version):
            if version == self.request.target_version:
                self.db.execute('CREATE TABLE migrated (id)')
                self.db.commit()
                (self.data/'scraper_config.json').write_text('changed')
                raise updates.UpdateError('test health failure')
            self.assertEqual(version,'dev-aaaaaaa')

        self.assertEqual(self._install(check)['status'],'rolled_back')
        self.assertEqual(read_version_metadata()['SOURCE_CHANNEL'],'dev')
        self.assertIsNone(self.db.execute("SELECT 1 FROM sqlite_master WHERE name='migrated'").fetchone())
        self.assertEqual((self.data/'scraper_config.json').read_text(),'{}')
        self.assertEqual((self.root/'server/revision').read_text(),'old')
        self.assertIn('SENA_VERSION=dev-aaaaaaa',self.env.read_text())

    def test_release_channels_use_published_tag_and_block_older_targets(self):
        def upstream(request):
            self.assertEqual(request.url.host,'api.github.com')
            path=request.url.path.split('/Sena-Repo/')[1]
            releases=[dict(tag_name=tag,name=tag,published_at='2026-12-24') for tag in ('v1.0.1','v1.1.0-rc.2')]
            if path == 'releases':return httpx.Response(200,json=releases)
            if path == 'releases/tags/dev-release':
                return httpx.Response(200,json={**releases[0],'tag_name':'dev-release','name':'dev-bbbbbbb'})
            if path.startswith('git/ref/tags/'):
                return httpx.Response(200,json={'object':{'type':'commit','sha':self.new}})
            self.assertEqual(path, f'compare/{self.old}...{self.new}')
            return httpx.Response(200,json={'status':'behind'})

        original=httpx.Client
        with patch.object(httpx,'Client',side_effect=lambda **k: original(transport=httpx.MockTransport(upstream), **k)):
            for channel, version in [('release','v1.0.1'),('beta','v1.1.0-rc.2'),('dev','dev-bbbbbbb')]:
                target=updates.resolve_release(channel,self.old)
                self.assertEqual(target['version'],version)
                self.assertTrue(target['blocked'])
