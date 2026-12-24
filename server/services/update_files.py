"""Update snapshots used by both the host installer and the socket worker."""

import os
import shutil
import sqlite3
import sys
import tempfile
from contextlib import closing
from pathlib import Path


CONFIG_FILES = ('.secrets_key', 'scraper_config.json', 'scan_settings.json', 'backup_settings.json',
                'config.yaml', 'steam_patch_index/patches.json')


def copy_database(source: Path, target: Path) -> None:
    if source.is_symlink() or target.is_symlink() or not source.is_file():
        raise ValueError('Invalid database snapshot path')
    with closing(sqlite3.connect(source.as_uri() + '?mode=ro', uri=True)) as src, \
            closing(sqlite3.connect(target)) as dst:
        src.backup(dst)
        if dst.execute('PRAGMA quick_check').fetchall() != [('ok',)]:
            raise ValueError('Database integrity check failed')


def healthy(payload: dict, version: str) -> bool:
    return isinstance(payload, dict) and payload.get('status') == 'ok' and (
        not version or payload.get('version') == version
    )


def snapshot(folder: Path, data: Path, files: list[Path], *, restore: bool) -> None:
    database = data / 'sena_repo.db'
    backup = folder / database.name
    if restore:
        if backup.exists():
            copy_database(backup, database)
        elif (folder / 'no-database').exists():
            for suffix in ('-wal', '-shm', '-journal', ''):
                database.with_name(database.name + suffix).unlink(missing_ok=True)
    elif database.exists():
        copy_database(database, backup)
    elif database.is_symlink() or any(data.glob('sena_repo.db-*')):
        raise ValueError('Incomplete database')
    else:
        (folder / 'no-database').touch()
    for i, path in enumerate([*files, *(data / name for name in CONFIG_FILES)]):
        saved = folder / f'file-{i}'
        if path.parent.is_symlink():
            raise ValueError('Invalid configuration directory')
        if not restore:
            if path.is_symlink() or path.is_file():
                shutil.copy2(path, saved, follow_symlinks=False)
                stat = path.lstat()
                os.chown(saved, stat.st_uid, stat.st_gid, follow_symlinks=False)
        elif saved.is_symlink() or saved.is_file():
            path.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(dir=path.parent) as temp:
                staged = Path(temp) / 'restore'
                shutil.copy2(saved, staged, follow_symlinks=False)
                stat = saved.lstat()
                os.chown(staged, stat.st_uid, stat.st_gid, follow_symlinks=False)
                staged.replace(path)
        else:
            path.unlink(missing_ok=True)


if __name__ == '__main__':
    import json

    if sys.argv[1] == 'health':
        sys.exit(0 if healthy(json.load(sys.stdin), sys.argv[2]) else 1)
    if sys.argv[1] not in ('backup', 'restore'):
        sys.exit(2)
    snapshot(Path(sys.argv[2]), Path(sys.argv[3]), list(map(Path, sys.argv[4:])),
             restore=sys.argv[1] == 'restore')
