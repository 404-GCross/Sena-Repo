<div align="center">

<img src="client/assets/icon.png" width="96" alt="Sena Repo" />

# Sena Repo

**自托管的跨平台视觉小说游戏库**

[English](README.md) | [简体中文](README_zh-CN.md)

![Release](https://img.shields.io/github/v/release/404-GCross/Sena-Repo)
![Downloads](https://img.shields.io/github/downloads/404-GCross/Sena-Repo/total)
![License](https://img.shields.io/github/license/404-GCross/Sena-Repo)
![Platform](https://img.shields.io/badge/platform-Windows%20%7C%20Android%20%7C%20Linux%20%7C%20macOS%20Preview-blue)

项目名中的 **Sena** 取自《[想要传达给你的爱恋](https://www.kungal.com/galgame/31)》的女主角[姬野星奏](https://www.kungal.com/galgame/character/38022)。

</div>

## 简介

**Sena Repo** 让你在自己的服务器或 NAS 上集中管理收藏的 Galgame。无论使用 Windows、Linux 还是 Android，你都可以浏览同一个游戏库，选择适合当前设备的版本下载安装。

服务端负责扫描游戏和补丁，整理作品资料。客户端负责下载和解压游戏，还能为本机已安装的 Steam 游戏应用补丁。

**macOS 预览版**：在[开发版发布页](https://github.com/404-GCross/Sena-Repo/releases/tag/dev-release)下载通用 DMG（macOS 12 及以上，Apple Silicon / Intel），打开后将 Sena Repo 拖入「应用程序」。预览版使用临时签名，未经 Apple 公证。

## 主要功能

- 🖼️ **游戏库管理** — 自动扫描游戏，获取封面、背景、简介和标签，支持按会社、标签和平台筛选。
- 📦 **多版本管理** — 在同一作品的详情页查看不同平台和语言的版本，按需选择下载。
- 🌐 **一键下载安装** — 自动下载并解压到指定目录。在 Windows 和 Linux 上，你可以将游戏作为「非 Steam 游戏」添加到 Steam 库；在 Windows 上还可以创建桌面快捷方式。
- 🎮 **Steam 补丁管理** — 按 Steam AppID 为已安装的游戏匹配汉化、音声等补丁，选好后一键应用。
- ✨ **智能体辅助** — 启用后，AI 可以帮你识别游戏、匹配作品资料、筛选封面，并判断补丁的安装目录。
- ☁️ **多种存储方式** — 游戏库和补丁库都可接入服务器本地目录或 OpenList，无需重新搬运已有收藏。

## 截图

<details>
<summary><strong>Windows / Linux · 桌面端</strong>（4 张）</summary>

以下为桌面客户端使用示例数据渲染的界面，点击图片可查看原图。

<table align="center">
  <tr valign="top">
    <td align="center" width="50%">
      <b>游戏库</b><br>
      <a href="Documentation/gallery/desktop-library.webp"><img src="Documentation/gallery/desktop-library.webp" width="100%" alt="桌面端游戏库的封面网格"></a>
    </td>
    <td align="center" width="50%">
      <b>游戏详情</b><br>
      <a href="Documentation/gallery/desktop-details.webp"><img src="Documentation/gallery/desktop-details.webp" width="100%" alt="桌面端的作品简介、标签和下载入口"></a>
    </td>
  </tr>
  <tr valign="top">
    <td align="center" width="50%">
      <b>下载管理</b><br>
      <a href="Documentation/gallery/desktop-downloads.webp"><img src="Documentation/gallery/desktop-downloads.webp" width="100%" alt="桌面端的下载进度和已完成任务"></a>
    </td>
    <td align="center" width="50%">
      <b>Steam 补丁管理</b><br>
      <a href="Documentation/gallery/desktop-steam-patches.webp"><img src="Documentation/gallery/desktop-steam-patches.webp" width="100%" alt="本机 Steam 游戏与补丁的匹配结果"></a>
    </td>
  </tr>
</table>

</details>

<details>
<summary><strong>Android · 移动端</strong>（3 张）</summary>

以下为 Android 客户端使用示例数据渲染的界面，点击图片可查看原图。

<table align="center">
  <tr valign="top">
    <td align="center" width="33%">
      <b>游戏库</b><br>
      <a href="Documentation/gallery/android-library.webp"><img src="Documentation/gallery/android-library.webp" width="100%" alt="Android 游戏库的双列封面网格"></a>
    </td>
    <td align="center" width="33%">
      <b>游戏详情</b><br>
      <a href="Documentation/gallery/android-details.webp"><img src="Documentation/gallery/android-details.webp" width="100%" alt="Android 上的作品简介和游戏资料"></a>
    </td>
    <td align="center" width="33%">
      <b>版本选择</b><br>
      <a href="Documentation/gallery/android-versions.webp"><img src="Documentation/gallery/android-versions.webp" width="100%" alt="Android 上的下载版本和安装目录选择框"></a>
    </td>
  </tr>
</table>

</details>

## 快速开始

先按照[快速开始指南](https://sena-repo.github.io/guide/quick-start)部署服务端，再[下载客户端](https://sena-repo.github.io/download)并连接到服务器。在客户端添加游戏目录，完成初始化后，服务端就会自动扫描你的收藏。

更多功能和配置说明见 [Sena Repo 官方文档](https://sena-repo.github.io/)。

## 贡献

欢迎反馈问题、提出建议、完善文档或提交代码。参与方式见[贡献指南](./CONTRIBUTING_zh-CN.md)。

## 特别鸣谢

Sena Repo 在开发过程中借鉴了以下开源项目。感谢各位作者和贡献者！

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

## 数据来源

Sena Repo 支持从 NextMoe、VNDB、Bangumi、Steam 和 Hikarinagi 获取游戏资料。通过 **NextMoe·未萌开放 API**（`https://api.nextmoe.dev/v2`）获取的 Galgame 数据，按要求署名为 **「鲲 Galgame 论坛」**。

## 免责声明

- 请仅使用 Sena Repo 管理你有权使用的游戏和应用，并自行确认所用资源及第三方组件符合法律和授权要求。如有侵权，请联系我们。
- 本项目不提供游戏本体、破解资源或绕过授权的功能，也不支持任何违法用途。
- 本项目使用 AI 辅助开发，尚未经过安全审计。将服务端开放到公网前，请先做好安全加固。
- 服务端更新可能影响已有数据的兼容性，请在升级前备份数据。

## 开源协议

Sena Repo 采用 [GNU Affero General Public License v3.0（AGPL-3.0）](./LICENSE)。你可以使用、复制、修改和分发本项目，也可以将其用于商业用途。

分发时，请保留版权和许可声明，并按协议要求提供相应的源代码。分发修改版时须沿用 AGPL-3.0。

如果你将修改版作为网络服务提供给用户，即使没有分发程序，也须在显著位置告知用户如何免费获取该版本的相应源代码。
