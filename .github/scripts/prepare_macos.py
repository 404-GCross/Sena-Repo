"""Configure a freshly generated Flutter macOS runner for the development DMG."""

import os
import plistlib
import re
from pathlib import Path


def replace(path, pattern, replacement):
    text, count = re.subn(pattern, replacement, path.read_text(), flags=re.MULTILINE)
    if not count:
        raise SystemExit(f'Unexpected Flutter template in {path}')
    path.write_text(text)


def prepare(sha):
    if not re.fullmatch('[0-9a-f]{40}', sha):
        raise SystemExit('Invalid build commit')
    replace(Path('lib/utils/version.dart'), r'^const appVersion = ".*";', f'const appVersion = "dev-{sha[:7]}";')
    runner = Path('macos/Runner')
    config = runner / 'Configs/AppInfo.xcconfig'
    replace(config, '^PRODUCT_NAME = .*', 'PRODUCT_NAME = Sena Repo')
    replace(config, '^PRODUCT_BUNDLE_IDENTIFIER = .*', 'PRODUCT_BUNDLE_IDENTIFIER = com.github.senarepo')
    replace(config, '^PRODUCT_COPYRIGHT = .*', 'PRODUCT_COPYRIGHT = Sena Repo contributors')
    project = Path('macos/Runner.xcodeproj/project.pbxproj')
    replace(project, r'MACOSX_DEPLOYMENT_TARGET = [0-9.]+;', 'MACOSX_DEPLOYMENT_TARGET = 12.0;')
    replace(project, r'sena_repo\.app', 'Sena Repo.app')
    scheme = project.parent / 'xcshareddata/xcschemes/Runner.xcscheme'
    replace(scheme, r'sena_repo\.app', 'Sena Repo.app')
    replace(runner / 'Base.lproj/MainMenu.xib', 'width="800" height="600"', 'width="1100" height="720"')

    info = runner / 'Info.plist'
    plist = plistlib.loads(info.read_bytes())
    plist.update(
        CFBundleDisplayName='Sena Repo',
        LSApplicationCategoryType='public.app-category.utilities',
        NSLocalNetworkUsageDescription='连接你在局域网中选择的 Sena Repo 服务端，读取游戏库并下载文件。',
        NSDownloadsFolderUsageDescription='在你选择的下载目录中保存和解压游戏。',
        NSDocumentsFolderUsageDescription='访问你选择的游戏、补丁和备份目录。',
        NSDesktopFolderUsageDescription='访问你选择的桌面文件和目录。',
        NSAppTransportSecurity={'NSAllowsLocalNetworking': True},
    )
    info.write_bytes(plistlib.dumps(plist))
    # Direct distribution needs persistent access to user-selected game/Steam paths and child tools.
    entitlements = runner / 'Release.entitlements'
    settings = plistlib.loads(entitlements.read_bytes())
    settings.pop('com.apple.security.app-sandbox', None)
    entitlements.write_bytes(plistlib.dumps(settings))


if __name__ == '__main__':
    prepare(os.environ['GITHUB_SHA'])
