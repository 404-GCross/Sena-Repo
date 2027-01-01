#!/bin/bash
set -euo pipefail

app='build/macos/Build/Products/Release/Sena Repo.app'
tools=build/macos-tools
mkdir -p "$app/Contents/Helpers" dist
cp "$tools/7zz" "$tools/aria2c" "$app/Contents/Helpers/"
cp -R "$tools/licenses" "$app/Contents/Resources/DownloadTools"
codesign --force --deep --sign - --timestamp=none "$app"
codesign --verify --deep --strict --verbose=2 "$app"

for executable in "$app/Contents/MacOS/Sena Repo" "$app/Contents/Helpers/"* "$app/Contents/Frameworks/"*.framework; do
  if [[ -d "$executable" ]]; then
    binary=$(basename "$executable" .framework)
    executable="$executable/$binary"
  fi
  lipo "$executable" -verify_arch x86_64 arm64
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/image" "$work/mount"
ditto "$app" "$work/image/Sena Repo.app"
ln -s /Applications "$work/image/Applications"
image="dist/Sena-Repo_macOS_dev-${GITHUB_SHA:0:7}_universal.dmg"
hdiutil create -volname 'Sena Repo' -srcfolder "$work/image" -format UDZO -fs HFS+ "$image"
hdiutil verify "$image"
hdiutil attach -readonly -nobrowse -mountpoint "$work/mount" "$image"
trap 'hdiutil detach "$work/mount" && rm -rf "$work"' EXIT
codesign --verify --deep --strict "$work/mount/Sena Repo.app"
python3 ../.github/scripts/smoke_macos.py "$work/mount/Sena Repo.app"
