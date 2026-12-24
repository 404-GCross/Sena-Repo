"""Detect long copied blocks and service dependencies on application entry points."""

import ast
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
BLOCK_SIZE = 32


def check_dependencies(path, source):
    for node in ast.walk(ast.parse(source, filename=str(path))):
        if isinstance(node, ast.Import):
            modules = [alias.name for alias in node.names]
        elif isinstance(node, ast.ImportFrom):
            modules = [node.module or '']
        else:
            continue
        for module in modules:
            if module.partition('.')[0] in {'api', 'cli', 'scan_patches', 'senacli'}:
                yield f'{path}:{node.lineno}: service imports {module}'


def check_blocks(files):
    seen = {}
    for path in files:
        source = path.read_text(encoding='utf-8')
        if path.parts[:2] == ('server', 'services'):
            yield from check_dependencies(path, source)
        lines = [(number, text.strip()) for number, text in enumerate(source.splitlines(), 1)
                 if text.strip().strip('(){}[],;') and not text.lstrip().startswith(('#', '//', 'import ', 'from '))]
        last_duplicate = -1
        for start in range(len(lines) - BLOCK_SIZE + 1):
            block = tuple(line for _, line in lines[start:start + BLOCK_SIZE])
            number = lines[start][0]
            if block in seen:
                if start > last_duplicate:
                    yield f'{path}:{number}: repeated block from {seen[block]}'
                last_duplicate = start + BLOCK_SIZE - 1
            else:
                seen[block] = f'{path}:{number}'


def sources():
    for folder, suffix in [('client/lib', '*.dart'), ('server', '*.py')]:
        for file in sorted((ROOT / folder).rglob(suffix)):
            path = file.relative_to(ROOT)
            if not {'vdf', 'tests', '__pycache__'}.intersection(path.parts) and not any(
                part.startswith('.') for part in path.parts
            ):
                yield path


if __name__ == '__main__':
    import os

    os.chdir(ROOT)
    problems = list(check_blocks(sources()))
    for problem in problems:
        print(problem, file=sys.stderr)
    sys.exit(bool(problems))
