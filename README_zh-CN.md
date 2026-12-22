<div align="center">

<img src="client/assets/icon.png" width="96" alt="Sena Repo" />

# Sena Repo

**自托管的跨平台视觉小说游戏库**

[English](README.md) | [简体中文](README_zh-CN.md)

![Release](https://img.shields.io/github/v/release/404-GCross/Sena-Repo)
![Downloads](https://img.shields.io/github/downloads/404-GCross/Sena-Repo/total)
![License](https://img.shields.io/github/license/404-GCross/Sena-Repo)
![Platform](https://img.shields.io/badge/platform-Windows%20%7C%20Android%20%7C%20Linux-blue)

项目名中的 **Sena** 取自《[想要传达给你的爱恋](https://www.kungal.com/galgame/31)》的女主角[姬野星奏](https://www.kungal.com/galgame/character/38022)。

</div>

## 简介

**Sena Repo** 让你在自己的服务器或 NAS 上集中管理收藏的 Galgame。无论使用 Windows、Linux 还是 Android，你都可以浏览同一个游戏库，选择适合当前设备的版本下载安装。

服务端负责扫描游戏和补丁，整理作品资料。客户端负责下载和解压游戏，还能为本机已安装的 Steam 游戏应用补丁。

## 主要功能

- 🖼️ **游戏库管理** — 自动扫描游戏，获取封面、背景、简介和标签，支持按会社、标签和平台筛选。
- 📦 **多版本管理** — 在同一作品的详情页查看不同平台和语言的版本，按需选择下载。
- 🌐 **一键下载安装** — 自动下载并解压到指定目录。在 Windows 和 Linux 上，你可以将游戏作为「非 Steam 游戏」添加到 Steam 库；在 Windows 上还可以创建桌面快捷方式。
- 🎮 **Steam 补丁管理** — 按 Steam AppID 为已安装的游戏匹配汉化、音声等补丁，选好后一键应用。
- ✨ **智能体辅助** — 启用后，AI 可以帮你识别游戏、匹配作品资料、筛选封面，并判断补丁的安装目录。
- ☁️ **多种存储方式** — 游戏库和补丁库都可接入服务器本地目录或 OpenList，无需重新搬运已有收藏。

## 截图

<table align="center">
  <tr valign="top">
    <td align="center" width="50%">
      <b>游戏库</b><br>
      <i>切换网格或列表视图，按会社、标签和平台筛选</i><br>
      <img src="Documentation/gallery/library.png" width="95%" alt="游戏库">
    </td>
    <td align="center" width="50%">
      <b>Steam 补丁管理</b><br>
      <i>配置补丁规则，查看匹配结果并应用补丁</i><br>
      <img src="Documentation/gallery/steam-patch.png" width="95%" alt="Steam 补丁管理">
    </td>
  </tr>
  <tr valign="top">
    <td align="center" width="50%">
      <b>游戏详情</b><br>
      <i>阅读作品简介，查看标签和可下载的版本</i><br>
      <img src="Documentation/gallery/detail-1.png" width="95%" alt="游戏详情">
    </td>
    <td align="center" width="50%">
      <b>资料编辑</b><br>
      <i>对比不同来源的资料，逐项选择要保留的内容</i><br>
      <img src="Documentation/gallery/edit.png" width="95%" alt="游戏资料编辑">
    </td>
  </tr>
  <tr valign="top">
    <td align="center" width="50%">
      <b>我的</b><br>
      <i>编辑个人资料、管理用户和调整设置</i><br>
      <img src="Documentation/gallery/profile.png" width="95%" alt="个人资料与设置">
    </td>
    <td width="50%"></td>
  </tr>
</table>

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
