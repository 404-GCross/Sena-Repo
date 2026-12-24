import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/game_provider.dart';
import '../services/download_service.dart';
import '../services/logger_service.dart';
import '../services/shortcut_service.dart';
import '../services/steam_integration_service.dart';
import '../utils/local_dirs.dart';
import 'app_dialog.dart';
import 'dialog_picker.dart';
import 'dialog_text_input.dart';
import 'feedback_dialog.dart';

class InstalledGameActions {
  final BuildContext context;
  final DownloadTask task;

  InstalledGameActions(this.context, this.task);

  Future<String?> _pickExecutable() async {
    final dir = task.outputPath;
    if (dir == null) return null;
    final files = await ShortcutService.findAllExecutables(dir, gameName: task.gameName);
    if (!context.mounted) return null;
    if (files.isEmpty) {
      await showFeedbackDialog(context, '未找到可执行文件');
      return null;
    }
    if (files.length == 1) return files.first;
    return chooseExecutable(context, files, dir);
  }

  Future<(String, String)> _artwork() async {
    var cover = task.coverUrl ?? '';
    var hero = task.bgUrl ?? '';
    if ((cover.isEmpty || hero.isEmpty) && task.gameId > 0) {
      final api = context.read<GameProvider>().api;
      if (task.serverBaseUrl != null && task.serverBaseUrl != api.baseUrl) return (cover, hero);
      try {
        final base = api.baseUrl;
        final game = await api.getGame(task.gameId);
        String media(String group, String? path) {
          if (path == null || path.isEmpty) return '';
          final name = path.split(RegExp(r'[/\\]')).last;
          return '$base/api/files/$group/$name';
        }

        if (cover.isEmpty) cover = media('covers', game.coverPath);
        if (hero.isEmpty) hero = media('backgrounds', game.bgPath);
      } catch (e) {
        LoggerService().warn('游戏插图回退到本地信息 game=${task.gameId} reason=${e.runtimeType}');
      }
    }
    return (cover, hero);
  }

  Future<void> addToSteam() async {
    try {
      final exe = await _pickExecutable();
      if (!context.mounted || exe == null) return;
      final (cover, hero) = await _artwork();
      if (!context.mounted || await LocalDirs.ensureSteamappsDir(context) == null) return;
      final service = SteamIntegrationService();
      var manageProcess = false;
      var pickedDirectory = false;
      var pickedUser = false;
      while (context.mounted) {
        final result = await service.addToSteam(
          gameName: task.gameName,
          exePath: exe,
          coverUrl: cover,
          heroUrl: hero,
          manageSteamProcess: manageProcess,
        );
        if (!context.mounted) return;
        if (!result.success && result.needsSteamShutdown && !manageProcess) {
          final confirmed = await confirmAppAction(
            context,
            section: '游戏启动　/　导入 Steam',
            title: '关闭 Steam 后导入？',
            action: '关闭并导入',
            message:
                'Steam 正在运行。需要先关闭 Steam 以安全写入 shortcuts.vdf，完成后会自动重新启动 Steam。\n\n${result.message}',
          );
          if (confirmed != true) return;
          manageProcess = true;
        } else if (!result.success && !pickedDirectory && result.message.contains('未配置 Steam 目录')) {
          final dir = await FilePicker.platform.getDirectoryPath(
            dialogTitle: '选择 Steam steamapps 目录',
          );
          if (dir == null) return;
          await service.setSteamappsDir(dir);
          pickedDirectory = true;
        } else if (!result.success && !pickedUser && result.message.contains('Steam 用户 ID')) {
          final user = await promptSteamUserId(context);
          if (user == null || user.isEmpty) return;
          await service.setSteamUserId(user);
          pickedUser = true;
        } else {
          await showFeedbackDialog(context, result.message, error: !result.success);
          return;
        }
      }
    } catch (error) {
      if (context.mounted) await showFeedbackDialog(context, '导入失败：$error', error: true);
    }
  }

  Future<void> createShortcut() async {
    if (!Platform.isWindows) {
      await showFeedbackDialog(context, '当前平台不支持创建桌面快捷方式');
      return;
    }
    try {
      final exe = await _pickExecutable();
      if (exe == null || !context.mounted) return;
      final (cover, _) = await _artwork();
      final icon = await ShortcutService.downloadCover(cover, task.gameName);
      final ok = await ShortcutService.createShortcut(
        gameName: task.gameName,
        exePath: exe,
        coverPath: icon,
      );
      if (context.mounted) {
        await showFeedbackDialog(context, ok ? '桌面快捷方式已创建' : '创建快捷方式失败', error: !ok);
      }
    } catch (error) {
      if (context.mounted) await showFeedbackDialog(context, '创建失败：$error', error: true);
    }
  }
}
