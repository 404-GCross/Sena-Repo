<div align="center">

<img src="client/assets/icon.png" width="96" alt="Sena Repo" />

# Sena Repo

**A self-hosted, cross-platform library for visual novels**

[English](README.md) | [简体中文](README_zh-CN.md)

![Release](https://img.shields.io/github/v/release/404-GCross/Sena-Repo)
![Downloads](https://img.shields.io/github/downloads/404-GCross/Sena-Repo/total)
![License](https://img.shields.io/github/license/404-GCross/Sena-Repo)
![Platform](https://img.shields.io/badge/platform-Windows%20%7C%20Android%20%7C%20Linux%20%7C%20macOS%20Preview-blue)

Sena Repo takes its name from [Himeno Sena](https://www.kungal.com/galgame/character/38022), one of the heroines of [*Koi x Shin Ai Kanojo*](https://www.kungal.com/galgame/31).

</div>

## Overview

With **Sena Repo**, you can keep your visual novel collection on your own server or NAS and browse the same library from Windows, Linux, or Android. Pick the version that suits your device and install it directly from the client.

The server scans your games and patches and organizes game metadata. The client downloads and extracts files and applies patches to locally installed Steam games.

**macOS preview:** Download the universal DMG for macOS 12 or later (Apple Silicon and Intel) from the [development release](https://github.com/404-GCross/Sena-Repo/releases/tag/dev-release). Open it and drag Sena Repo into Applications. The preview is ad-hoc signed and has not been notarized by Apple.

## Key Features

- 🖼️ **Library management** — Automatically scan your collection and fetch cover art, backgrounds, descriptions, and tags. Filter games by studio, tag, or platform.
- 📦 **Multiple versions** — Browse platform and language variants on a single game page and choose which one to download.
- 🌐 **One-click installation** — Download and extract games to a folder of your choice. Add them to Steam as non-Steam games on Windows and Linux, or create desktop shortcuts on Windows.
- 🎮 **Steam patches** — Find translations, voice packs, and other patches for installed games by Steam AppID. Choose a patch and apply it in one click.
- ✨ **Optional AI assistance** — Identify games, match metadata, check cover art, and work out where to install patches.
- ☁️ **Storage options** — Use local folders on your server or connect OpenList for both games and patches. Your files can stay where they are.

## Screenshots

<details>
<summary><strong>Windows / Linux · Desktop</strong> (4 screenshots)</summary>

These desktop views use sample data. Click any image to view it at full size.

<table align="center">
  <tr valign="top">
    <td align="center" width="50%">
      <b>Library</b><br>
      <a href="Documentation/gallery/desktop-library.webp"><img src="Documentation/gallery/desktop-library.webp" width="100%" alt="Grid of game covers in the desktop library"></a>
    </td>
    <td align="center" width="50%">
      <b>Game Details</b><br>
      <a href="Documentation/gallery/desktop-details.webp"><img src="Documentation/gallery/desktop-details.webp" width="100%" alt="Game synopsis, tags, and download options on desktop"></a>
    </td>
  </tr>
  <tr valign="top">
    <td align="center" width="50%">
      <b>Downloads</b><br>
      <a href="Documentation/gallery/desktop-downloads.webp"><img src="Documentation/gallery/desktop-downloads.webp" width="100%" alt="Active and completed downloads on desktop"></a>
    </td>
    <td align="center" width="50%">
      <b>Steam Patches</b><br>
      <a href="Documentation/gallery/desktop-steam-patches.webp"><img src="Documentation/gallery/desktop-steam-patches.webp" width="100%" alt="Patches matched to locally installed Steam games"></a>
    </td>
  </tr>
</table>

</details>

<details>
<summary><strong>Android · Mobile</strong> (3 screenshots)</summary>

These Android views use sample data. Tap any image to view it at full size.

<table align="center">
  <tr valign="top">
    <td align="center" width="33%">
      <b>Library</b><br>
      <a href="Documentation/gallery/android-library.webp"><img src="Documentation/gallery/android-library.webp" width="100%" alt="Two-column grid of game covers on Android"></a>
    </td>
    <td align="center" width="33%">
      <b>Game Details</b><br>
      <a href="Documentation/gallery/android-details.webp"><img src="Documentation/gallery/android-details.webp" width="100%" alt="Game synopsis and metadata on Android"></a>
    </td>
    <td align="center" width="33%">
      <b>Version Selection</b><br>
      <a href="Documentation/gallery/android-versions.webp"><img src="Documentation/gallery/android-versions.webp" width="100%" alt="Choosing a game version and install folder on Android"></a>
    </td>
  </tr>
</table>

</details>

## Quick Start

Follow the [quick start guide](https://sena-repo.github.io/guide/quick-start) to deploy the server. Then [download the client](https://sena-repo.github.io/download), connect to your server, and add your game folders. The server scans your collection automatically when you finish setup.

See the [documentation](https://sena-repo.github.io/) for more features and configuration options. The guides are in Simplified Chinese.

## Contributing

Bug reports, feature requests, documentation improvements, and code contributions are all welcome. See the [contributing guide](./CONTRIBUTING.md) to get started.

## Acknowledgments

Sena Repo draws on the following open-source projects. Thank you to their authors and contributors!

- [mcmilk/7-Zip-zstd](https://github.com/mcmilk/7-Zip-zstd)
- [OpenListTeam/OpenList](https://github.com/OpenListTeam/OpenList)
- [KunMoe/kun-galgame-forum](https://github.com/KunMoe/kun-galgame-forum)
- [Ringyuki/shionlib](https://github.com/Ringyuki/shionlib)
- [xm486/YukiHub](https://github.com/xm486/YukiHub)
- [INK666/myGal](https://github.com/INK666/myGal)
- [JosefNemec/Playnite](https://github.com/JosefNemec/Playnite)
- [huoshen80/ReinaManager](https://github.com/huoshen80/ReinaManager)
- [Saramanda9988/LunaBox](https://github.com/Saramanda9988/LunaBox)
- [bggRGjQaUbCoE/PiliPlus](https://github.com/bggRGjQaUbCoE/PiliPlus)
- [moraroy/NonSteamLaunchers-On-Steam-Deck](https://github.com/moraroy/NonSteamLaunchers-On-Steam-Deck)

## Data Sources

Sena Repo can fetch game metadata from NextMoe, VNDB, Bangumi, Steam, and Hikarinagi. Galgame data retrieved through the **NextMoe Open API** (`https://api.nextmoe.dev/v2`) is credited to **Kun Galgame Forum** as required by the provider.

## Disclaimer

- Only manage games and applications you have the right to use. You are responsible for complying with applicable laws and licenses for your files and third-party components. Please contact us if you believe the project infringes your rights.
- Sena Repo does not provide games, cracked software, or tools to bypass licensing restrictions. It does not support unlawful use.
- Sena Repo is developed with AI assistance and has not undergone a security audit. Harden your server before exposing it to the public internet.
- Server updates may change how data is stored. Back up your data before upgrading.

## License

Sena Repo is licensed under the [GNU Affero General Public License v3.0 (AGPL-3.0)](./LICENSE). You may use, copy, modify, and distribute the software, including for commercial purposes.

When distributing the software, keep the copyright and license notices and provide the corresponding source code as required by the license. Distribute modified versions under the same license.

If users interact with your modified version over a network, you must prominently offer them access to its corresponding source code at no charge, even if you do not distribute the software itself.
