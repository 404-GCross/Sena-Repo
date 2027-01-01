"""Exercise the helpers and launch the packaged application on a clean CI host."""

import io
import os
import subprocess
import sys
import tempfile
import threading
import zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


def test_tools(helpers):
    payload = io.BytesIO()
    member = '测试 Game.app/Contents/Info.plist'
    with zipfile.ZipFile(payload, 'w', zipfile.ZIP_DEFLATED) as archive:
        archive.writestr(member, b'Sena Repo')

    class Fixture(BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header('Content-Length', str(len(payload.getvalue())))
            self.send_header('ETag', '"fixture"')
            self.end_headers()
            self.wfile.write(payload.getvalue())

    with tempfile.TemporaryDirectory() as work, HTTPServer(('127.0.0.1', 0), Fixture) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run([
                helpers / 'aria2c', '--no-conf=true', '--no-netrc=true', '--follow-torrent=false',
                '--follow-metalink=false', '--enable-rpc=false', '--enable-dht=false', '--enable-dht6=false',
                '--bt-enable-lpd=false', '--check-certificate=true', '--no-proxy=127.0.0.1',
                '--file-allocation=none', f'--stop-with-process={os.getpid()}', '--input-file=-',
            ], input=f'http://127.0.0.1:{server.server_port}/fixture.zip\n  out=game.zip\n',
                text=True, check=True, cwd=work, timeout=20)
        finally:
            server.shutdown()
        if (Path(work) / 'game.zip').read_bytes() != payload.getvalue():
            raise RuntimeError('Download mismatch')
        seven = helpers / '7zz'
        listing = subprocess.check_output([seven, 'l', '-slt', '-ba', '-sccUTF-8', '--', 'game.zip'], cwd=work)
        if f'Path = {member}'.encode() not in listing:
            raise RuntimeError('Archive listing mismatch')
        subprocess.run([seven, 'x', '-y', '-sccUTF-8', '-oextracted', '--', 'game.zip'], cwd=work, check=True)
        if (Path(work) / 'extracted' / member).read_bytes() != b'Sena Repo':
            raise RuntimeError('Extraction mismatch')


def test_launch(contents):
    logs = Path.home() / 'Library/Application Support/com.github.senarepo/logs/device'
    before = set(logs.glob('*/*.jsonl'))
    proc = subprocess.Popen([contents / 'MacOS/Sena Repo'])
    try:
        try:
            proc.wait(timeout=12)
        except subprocess.TimeoutExpired:
            pass
        if proc.poll() is not None:
            raise RuntimeError(f'Client exited early: {proc.returncode}')
        records = '\n'.join(f.read_text() for f in set(logs.glob('*/*.jsonl')) - before)
        if 'macOS first frame rendered' not in records:
            raise RuntimeError('The packaged app did not render its first frame')
        if any(s in records for s in ('Flutter framework error', 'Uncaught platform error', 'Uncaught zone error')):
            raise RuntimeError('Flutter reported an error during startup')
        print('macOS app rendered its first frame and stayed running')
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


if __name__ == '__main__':
    contents = Path(sys.argv[1]).resolve() / 'Contents'
    test_tools(contents / 'Helpers')
    test_launch(contents)
