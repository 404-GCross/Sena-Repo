part of '../download_service.dart';

extension _GameInstall on DownloadService {
  Future<void> _runWithPassword(DownloadTask t, String password) async {
    final origin = LoggerService().effectiveContext;
    try {
      final dir = await _taskDir(t);
      final supportDir = (await getApplicationSupportDirectory()).path;
      final tmp = File(_tempArchivePath(supportDir, t));
      if (_stopped(t)) return;
      final (outDir, gameDir) = await _installLocation(t, dir);
      if (_stopped(t)) return;

      if (await tmp.exists()) {
        final archiveBytes = await tmp.length();
        if (!await _ensureFreeSpace(t, outDir, archiveBytes + 256 * 1024 * 1024)) {
          return;
        }
      }
      if (_stopped(t)) return;
      t.state = DownloadStatus.extracting;
      t.progress = 0.0;
      _emit();
      await Future.delayed(const Duration(milliseconds: 100));
      if (_stopped(t)) return;
      await _extract(tmp.path, outDir, gameDir, null, password, t);
      try {
        await tmp.delete();
      } catch (_) {}
      t.state = DownloadStatus.done;
      t.outputPath = "$outDir${Platform.pathSeparator}$gameDir";
      _logTaskEvent('download.completed', '已使用密码完成解压', t, origin: origin);
      _emit();
      NotificationService().showCompleted(id: t.gameId, gameName: t.gameName);
    } catch (e) {
      NotificationService().cancel(t.gameId);
      if (e is! ArchiveRollbackException && _stopped(t)) return;
      final errStr = "$e";
      if (_isEncryptedError(errStr)) {
        t.needsPassword = true;
        t.state = DownloadStatus.failed;
        t.error = "需要密码";
      } else {
        t.state = DownloadStatus.failed;
        t.error = errStr;
      }
      _logTaskEvent(
        'download.failed',
        t.needsPassword ? '压缩包密码未通过' : '使用密码解压失败（${e.runtimeType}）',
        t,
        level: LogLevel.error,
        origin: origin,
      );
      _emit();
    }
  }

  Future<void> _run(DownloadTask t) async {
    final origin = LoggerService().effectiveContext;
    try {
      final dir = await _taskDir(t);
      final supportDir = (await getApplicationSupportDirectory()).path;
      final tmp = File(_tempArchivePath(supportDir, t));
      if (_stopped(t)) return;
      final (outDir, gameDir) = await _installLocation(t, dir);
      if (_stopped(t)) return;

      if (t.downloadUrl.isEmpty) {
        if (t.authUserId == null || tokenForServer(t.serverBaseUrl, userId: t.authUserId) == null) {
          t.state = DownloadStatus.paused;
          t.error = '请先登录原服务器和账号再继续下载';
          _emit();
          return;
        }
        await _refreshSignedDownloadLink(t);
        await refreshPasswordFromServer(t);
      }
      if (t.expectedBytes > 0 &&
          !await _ensureFreeSpace(t, dir, t.expectedBytes * 2 + 512 * 1024 * 1024)) {
        return;
      }

      // Download + extract with extract-level retry
      const maxExtractRetries = 2;
      for (int retry = 0; retry <= maxExtractRetries; retry++) {
        if (t._cancelled) {
          try {
            await tmp.delete();
          } catch (_) {}
          return;
        }
        if (t.state == DownloadStatus.paused) return;

        // Phase 1: download
        t.state = DownloadStatus.downloading;
        _onDownloadStarted();
        _emit();
        NotificationService().showDownloadProgress(
          id: t.gameId,
          gameName: t.gameName,
          progress: 0,
          receivedBytes: 0,
          totalBytes: t.totalBytes,
        );
        await _download(t, tmp);
        if (_stopped(t)) return;
        if (t.expectedBytes > 0 && await tmp.exists()) {
          final actual = await tmp.length();
          if (actual != t.expectedBytes) {
            final contentLength = t.totalBytes;
            if (contentLength > 0 && actual == contentLength) {
              // The library record is stale; trust the transfer length.
              LoggerService().warn(
                "server size metadata stale: expected=${t.expectedBytes} "
                "contentLength=$contentLength actual=$actual",
              );
            } else {
              LoggerService().warn(
                "download size mismatch: expected=${t.expectedBytes} "
                "contentLength=$contentLength actual=$actual",
              );
              try {
                await tmp.delete();
              } catch (_) {}
              t.receivedBytes = 0;
              t.totalBytes = 0;
              throw Exception("下载文件大小不符：服务端声明 ${t.expectedBytes} 字节，实际 $actual 字节");
            }
          }
        }
        // The archive already occupies disk; extraction needs roughly its
        // size again. Check before handing the file to 7-Zip.
        if (await tmp.exists()) {
          final archiveBytes = await tmp.length();
          if (!await _ensureFreeSpace(t, outDir, archiveBytes + 256 * 1024 * 1024)) {
            return;
          }
        }
        if (t._cancelled) {
          try {
            await tmp.delete();
          } catch (_) {}
          return;
        }
        if (t.state == DownloadStatus.paused) return;

        // Check if APK — move to output dir, skip extraction
        if (t.fileName.toLowerCase().endsWith(".apk")) {
          t.isApk = true;
          final tree = await SafeFileTree.open(outDir);
          final apkFile = File(await tree.checkedPath(gameDir));
          await _publishInstall(() async {
            if (_stopped(t)) return;
            await tree.checkedPath(gameDir);
            try {
              await tmp.rename(apkFile.path);
            } on FileSystemException {
              final staging = await Directory(outDir).createTemp('.sena_apk_');
              try {
                final copy = await tmp.copy('${staging.path}${Platform.pathSeparator}package.apk');
                if (_stopped(t)) return;
                await tree.checkedPath(gameDir);
                await copy.rename(apkFile.path);
                await _deleteFileQuietly(tmp.path);
              } finally {
                await staging.delete(recursive: true);
              }
            }
          });
          if (_stopped(t)) return;
          t.state = DownloadStatus.done;
          t.outputPath = apkFile.path;
          t.progress = 1.0;
          _logTaskEvent(
            'download.completed',
            'APK 已下载并保存',
            t,
            fields: {'bytes': t.receivedBytes},
            origin: origin,
          );
          _emit();
          NotificationService().showCompleted(id: t.gameId, gameName: t.gameName);
          return;
        }

        // Phase 2: extract
        t.state = DownloadStatus.extracting;
        t.progress = 0.0;
        _emit();
        await Future.delayed(const Duration(milliseconds: 100));
        try {
          final presetPassword = t.extractPassword?.trim() ?? "";
          if (presetPassword.isNotEmpty) t._triedPresetPassword = true;
          await _extract(
            tmp.path,
            outDir,
            gameDir,
            (p) {
              if (p > t.progress) {
                t.progress = p;
                _emit();
              }
            },
            presetPassword.isEmpty ? null : presetPassword,
            t,
          );
          t.progress = 1.0;
          _emit();

          try {
            await tmp.delete();
          } catch (_) {}
          break; // success
        } catch (e) {
          if (e is ArchiveRollbackException) rethrow;
          if (t._cancelled) {
            try {
              await tmp.delete();
            } catch (_) {}
            return;
          }
          if (t.state == DownloadStatus.paused) return;
          final errStr = "$e";
          if (_isEncryptedError(errStr)) rethrow;
          if (_isExtractorMissingError(errStr)) rethrow;
          // Re-download only for likely-truncated downloads; a bad source or an
          // incompatible extractor would fail the same way three times.
          final retryable = _isArchiveIntegrityError(errStr) && _looksTruncatedDownload(errStr);
          if (retryable && retry < maxExtractRetries) {
            _logTaskEvent(
              'download.retry',
              '下载文件可能不完整，将重新下载',
              t,
              fields: {'retry': retry + 1},
              level: LogLevel.warning,
              origin: origin,
            );
            try {
              await tmp.delete();
            } catch (_) {}
            if (_stopped(t)) return;
            t.receivedBytes = 0;
            t.totalBytes = 0;
            t.state = DownloadStatus.retrying;
            _emit();
            await Future.delayed(const Duration(seconds: 2));
            if (_stopped(t)) return;
            continue;
          }
          rethrow;
        }
      }

      // Phase 3: done
      t.state = DownloadStatus.done;
      t.outputPath = "$outDir${Platform.pathSeparator}$gameDir";
      _emit();
      LoggerService().record(
        LogLevel.info,
        "download.completed",
        "下载与解压完成",
        module: "download",
        taskId: t.taskId,
        fields: {"game": t.gameName, "bytes": t.receivedBytes},
        origin: origin,
      );
      NotificationService().showCompleted(id: t.gameId, gameName: t.gameName);
    } catch (e) {
      if (e is ArchiveRollbackException) {
        _logTaskEvent(
          'download.rollback_failed',
          '恢复原文件未完成，已保留备份',
          t,
          level: LogLevel.error,
          origin: origin,
        );
        NotificationService().cancel(t.gameId);
        t.state = DownloadStatus.failed;
        t.needsPassword = false;
        t.error = "$e";
        _emit();
        return;
      }
      if (t._cancelled) {
        NotificationService().cancel(t.gameId);
        return;
      }
      if (t.state == DownloadStatus.paused) return;
      NotificationService().cancel(t.gameId);
      final errStr = "$e";
      LoggerService().record(
        LogLevel.error,
        "download.failed",
        "下载或解压失败",
        module: "download",
        taskId: t.taskId,
        fields: {"game": t.gameName, "status": t.status},
        origin: origin,
        error: e,
        stackTrace: StackTrace.current,
      );
      // Check if archive is password-protected
      if (_isEncryptedError(errStr)) {
        final presetPassword = t.extractPassword?.trim() ?? "";
        if (presetPassword.isNotEmpty && !t._triedPresetPassword) {
          t._triedPresetPassword = true;
          t.state = DownloadStatus.extracting;
          t.error = null;
          t.needsPassword = false;
          _emit();
          await _runWithPassword(t, presetPassword);
          return;
        }
        t.needsPassword = true;
        t.state = DownloadStatus.failed;
        t.error = "需要密码";
      } else {
        t.state = DownloadStatus.failed;
        t.error = errStr;
      }
      _emit();
    } finally {
      await _releaseWorker(t);
    }
  }

  Future<void> _releaseWorker(DownloadTask t) async {
    try {
      if (t._cancelled) await _cleanupTemp(t);
    } finally {
      _runningTasks.remove(t);
      if (t.state == DownloadStatus.paused && t._resumeRequested) {
        t._resumeRequested = false;
        t.state = DownloadStatus.pending;
        _emit();
      }
      _onDownloadEnded();
      _scheduleDownloads();
    }
  }

  bool _isEncryptedError(String err) {
    final lower = err.toLowerCase();
    return lower.contains("password") ||
        lower.contains("encrypted") ||
        lower.contains("wrong password") ||
        lower.contains("can't open encrypted") ||
        err.contains("压缩包需要密码") ||
        err.contains("密码不正确") ||
        err.contains("需要密码");
  }

  bool _isExtractorMissingError(String err) {
    final lower = err.toLowerCase();
    return lower.contains("permission denied") ||
        lower.contains("cannot run") ||
        lower.contains("no such file") ||
        lower.contains("process exception") ||
        lower.contains("not executable") ||
        lower.contains("bad elf") ||
        lower.contains("解压组件未就绪") ||
        lower.contains("解压组件校验失败") ||
        lower.contains("解压组件与设备不兼容") ||
        lower.contains("exec format error") ||
        lower.contains("cannot execute");
  }

  /// True when the error points at a truncated transfer rather than a bad
  /// source file or an extractor problem.
  bool _looksTruncatedDownload(String err) {
    final lower = err.toLowerCase();
    return lower.contains("unexpected end") ||
        lower.contains("headers error") ||
        lower.contains("文件不完整") ||
        lower.contains("下载不完整");
  }

  bool _isArchiveIntegrityError(String err) {
    final lower = err.toLowerCase();
    return lower.contains("crc failed") ||
        lower.contains("crc error") ||
        lower.contains("crc_error") ||
        lower.contains("data error") ||
        lower.contains("checksum") ||
        lower.contains("压缩包校验失败") ||
        lower.contains("文件可能已损坏") ||
        lower.contains("下载不完整") ||
        lower.contains("archive is corrupted") ||
        lower.contains("unexpected end") ||
        lower.contains("headers error");
  }

  String _extractFailedArchivePath(String err) {
    // Only real per-file failures name the entry; a generic ERROR/exit line
    // used to be shown as if it were the failing file.
    final patterns = [
      RegExp(r'CRC Failed\s*:\s*([^\r\n]+)', caseSensitive: false),
      RegExp(r'Data Error\s*:\s*([^\r\n]+)', caseSensitive: false),
      RegExp(r'Can ?not open file\s*:\s*([^\r\n]+)', caseSensitive: false),
    ];
    for (final pattern in patterns) {
      final match = pattern.firstMatch(err);
      final value = match?.group(1)?.trim();
      if (value != null && value.isNotEmpty) return value;
    }
    return "";
  }

  String _firstLine(String value) {
    final line = value.split(RegExp(r"\r?\n")).first.trim();
    if (line.isEmpty) return "无输出";
    return line.length > 200 ? line.substring(0, 200) : line;
  }

  bool _isContentCorruptError(String error) {
    return error.contains("内容校验失败") ||
        error.contains("压缩包格式无效") ||
        error.contains("压缩包无法读取") ||
        error.contains("文件不完整") ||
        error.contains("下载不完整") ||
        error.contains("下载文件大小不符");
  }

  String _formatToolError(String err) {
    final raw = err.trim();
    if (raw.isEmpty) return "解压工具执行失败";
    if (_isEncryptedError(raw)) return "压缩包需要密码或密码不正确";
    final lower = raw.toLowerCase();
    if (lower.contains("headers error") ||
        lower.contains("unexpected end") ||
        lower.contains("is not archive") ||
        lower.contains("cannot open as archive") ||
        lower.contains("can not open as archive")) {
      return "压缩包格式无效或文件不完整（7-Zip: ${_firstLine(raw)}）。点击重试将重新下载。";
    }
    if (lower.contains("no space left") || lower.contains("not enough space")) {
      return "存储空间不足，无法解压";
    }
    if (lower.contains("permission denied") ||
        lower.contains("access is denied") ||
        lower.contains("cannot create")) {
      return "没有写入权限，无法解压到目标目录";
    }
    if (_isArchiveIntegrityError(raw)) {
      final failedPath = _extractFailedArchivePath(raw);
      final suffix = failedPath.isEmpty ? "" : "\n失败文件: $failedPath";
      return "压缩包内容校验失败（7-Zip: ${_firstLine(raw)}）$suffix。点击重试将重新下载。";
    }
    return raw;
  }

  // ── download ──
}
