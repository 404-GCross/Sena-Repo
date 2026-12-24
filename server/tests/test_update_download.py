import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from services import update_download as download
from services.server_update import UpdateError


class DownloadTests(unittest.TestCase):
    def test_real_partial_fetch_only_gets_the_pinned_server_blobs(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / 'origin'
            repo.mkdir()

            def git(*args):
                return subprocess.check_output(['git', *args], cwd=repo, text=True).strip()

            git('init', '-q')
            git('config', 'uploadpack.allowFilter', 'true')
            git('config', 'uploadpack.allowAnySHA1InWant', 'true')
            server = repo / 'server'
            server.mkdir()
            for filename in ('main.py', 'updater.py', 'install.sh', 'requirements.txt'):
                (server / filename).write_text(filename)
            (repo / 'VERSION').write_text('1.0.0')
            (repo / 'client.bin').write_bytes(os.urandom(1024 * 128))
            git('add', 'VERSION', 'client.bin', 'server')
            git('-c', 'user.name=test', '-c', 'user.email=test@example.org', 'commit', '-qm', 'fixture')
            sha = git('rev-parse', 'HEAD')
            excluded = git('rev-parse', 'HEAD:client.bin')
            seen = []
            with patch.object(download, 'SOURCE', repo.as_uri()), patch.object(download, 'mirror_candidates', return_value=[]):
                source = download.fetch(Path(tmp), sha, seen.append)
            self.assertEqual((source / 'main.py').read_text(), 'main.py')
            self.assertEqual((source.parent / 'VERSION').read_text(), '1.0.0')
            objects = git('-C', str(source.parent), 'cat-file', '--batch-all-objects', '--batch-check=%(objectname)')
            self.assertNotIn(excluded, objects)
            self.assertEqual(seen[-1]['action'], 'verify')
            self.assertEqual(seen[-1]['total'], 5)
            self.assertGreater(seen[-1]['bytes'], 0)

    def test_stalled_fetch_stops_and_retries_without_emitting_private_git_output(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(download, 'GIT', [sys.executable]), \
             patch.object(download, 'STALL_SECONDS', 0.1):
            with self.assertRaisesRegex(download.TransferError, '无传输进展'):
                download._transfer(Path(tmp), os.environ, ['-c', 'import signal; signal.pause()'],
                                   download.time.monotonic() + 5, self.fail)

        progress = []
        with patch.object(download, 'mirror_candidates', return_value=['https://example.org/secret']), \
             patch.object(download, '_fetch_source', side_effect=[download.TransferError('超时'), Path('ok')]):
            self.assertEqual(download.fetch(Path('local'), 'a' * 40, progress.append), Path('ok'))
        self.assertEqual([e['source'] for e in progress], ['official', 'mirror'])
        self.assertIn('超时', progress[-1]['retry'])
        self.assertNotIn('secret', str(progress))

    def test_progress_uses_measured_values_not_remote_messages(self):
        self.assertEqual(download._stats(b'Receiving objects:  50% (7/14), 128.50 KiB | 1.00 MiB/s'),
                         {'done': 7, 'total': 14, 'bytes': 131584, 'speed': 1048576})
        self.assertEqual(download._stats(b'error: unexpected remote response'), {})
        with self.assertRaises(UpdateError):
            download.fetch(Path('local'), 'main')

    def test_reconnect_is_bounded_and_does_not_expose_remote_diagnostics(self):
        problem = download._failure(b'fatal: https://example.org/private returned error: 502')
        events = []
        with patch.object(download, 'mirror_candidates', return_value=[]), \
             patch.object(download, '_fetch_source', side_effect=problem) as sender, \
             self.assertRaisesRegex(UpdateError, 'HTTP 502') as caught:
            download.fetch(Path('local'), 'b' * 40, events.append)
        self.assertEqual(sender.call_count, 2)
        self.assertEqual(sender.call_args_list[0].args[-1], sender.call_args_list[1].args[-1])
        self.assertNotIn('private', str(caught.exception) + str(events))
