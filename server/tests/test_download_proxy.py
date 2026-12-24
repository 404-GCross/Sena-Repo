import asyncio
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import httpx
from fastapi import HTTPException, Request

from api import download


class ProxyDownloadTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.version = SimpleNamespace(game_id=1, id=2, source_id=3, filename='test.zip',
                                       file_size=6, source_path='/test.zip')
        self.calls = []
        self.tag = '"file"'
        self.target = 'https://cdn.test/test'
        self.wrong_range = False
        for name, value in (
            ('_openlist_adapter', AsyncMock(return_value=object())),
            ('_open_openlist_proxy_stream', self.upstream),
            ('_openlist_proxy_lock', AsyncMock(return_value=asyncio.Lock())),
            ('_openlist_proxy_semaphore', AsyncMock(return_value=asyncio.Semaphore(2))),
            ('_OPENLIST_PROXY_OPEN_COOLDOWN_SECONDS', 0),
            ('_OPENLIST_PROXY_SEGMENT_BYTES', 3),
        ):
            item = patch.object(download, name, value)
            item.start()
            self.addCleanup(item.stop)

    async def upstream(self, adapter, version, byte_range):
        self.calls.append(byte_range)
        data = b'abcdef'
        headers = {'etag': self.tag}
        if byte_range:
            start, end = map(int, byte_range[6:].split('-'))
            headers['content-range'] = f'bytes {start}-{end}/{7 if self.wrong_range else 6}'
            data = data[start:end + 1]
        request = httpx.Request('GET', f'{self.target}?nonce={len(self.calls)}')
        return AsyncMock(), httpx.Response(206 if byte_range else 200, request=request,
                                           content=data, headers=headers)

    async def get(self, **headers):
        scope = {'type': 'http', 'method': 'GET', 'headers': [(k.encode(), v.encode()) for k, v in headers.items()]}
        return await download._serve_openlist_proxy_download(Request(scope), self.version, None)

    async def test_only_stable_upstream_entity_can_be_assembled(self):
        probe = await self.get(range='bytes=0-0')
        self.assertEqual((probe.status_code, probe.body, self.calls), (206, b'a', ['bytes=0-0']))
        tag = probe.headers['etag']
        result = await self.get(**{'if-match': tag, 'range': 'bytes=1-5'})
        self.assertEqual(result.headers['etag'], tag)
        body = result.body_iterator
        self.assertEqual(await anext(body), b'bcd')
        self.tag = '"replacement"'
        with self.assertRaises(HTTPException) as error:
            await anext(body)
        self.assertEqual(error.exception.status_code, 412)
        self.tag = '"file"'
        self.target = 'https://another.test/test'
        with self.assertRaises(HTTPException) as error:
            await self.get(**{'if-match': tag})
        self.assertEqual(error.exception.status_code, 412)

    async def test_weak_validator_does_not_combine_upstream_requests(self):
        self.tag = 'W/"file"'
        result = await self.get(range='bytes=2-5')
        self.assertEqual(result.status_code, 200)
        self.assertNotIn('etag', result.headers)
        self.assertEqual(b''.join([part async for part in result.body_iterator]), b'abcdef')
        self.assertEqual(self.calls, ['bytes=0-0', None])

    async def test_wrong_total_fails_before_sending_206(self):
        self.wrong_range = True
        with self.assertRaises(HTTPException) as error:
            await self.get(range='bytes=0-0')
        self.assertEqual(error.exception.status_code, 502)
