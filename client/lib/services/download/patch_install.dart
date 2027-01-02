part of '../download_service.dart';

class _PausedPatch {
  final (String, String, String, String, String, String?, String?) key;
  final File file;
  final DownloadTask task;

  const _PausedPatch(this.key, this.file, this.task);
}

extension _PatchInstall on DownloadService {
  Future<(String?, String?)> _installPatch({
    String? taskId,
    required String appId,
    required String downloadUrl,
    required String patchFilename,
    required String installDir,
    String? patchDir,
    String? targetDir,
    String? patchLookupKey,
    required String sourceType,
    required int expiresAt,
    String? serverBaseUrl,
    required String expectedSha256,
    Future<void> Function(String digest, List<String> files)? inspectOnly,
    void Function(PatchProgress)? onProgress,
  }) async {
    final taskToken = tokenForServer(serverBaseUrl);
    final taskUserId = userIdForServer(serverBaseUrl);
    if (taskUserId == null || taskToken == null) return ('请先登录原服务器和账号', null);
    final dir = await downloadDir;
    if (_patchInjections.containsKey(appId)) return ('此游戏已有补丁任务', null);
    final cacheKey = sha256
        .convert(
          utf8.encode(
            jsonEncode([serverBaseUrl, taskUserId, appId, patchLookupKey, patchFilename]),
          ),
        )
        .toString();
    final ext = patchFilename.contains(".")
        ? patchFilename.substring(patchFilename.lastIndexOf("."))
        : "";
    if (!RegExp(r'^\.[A-Za-z0-9]{1,8}$').hasMatch(ext)) return ('补丁扩展名无效', null);
    final preparedFile = File("$dir${Platform.pathSeparator}.patch_$cacheKey$ext");
    final resumeKey = (cacheKey, dir, expectedSha256, sourceType, installDir, patchDir, targetDir);
    final previous = inspectOnly == null && _pausedPatches[appId]?.key.$1 == cacheKey
        ? _pausedPatches.remove(appId)
        : null;
    final resume = previous?.key == resumeKey ? previous : null;
    final task = DownloadTask(
      taskId: taskId,
      gameId: appId.hashCode,
      versionId: appId.hashCode,
      fileName: patchFilename,
      downloadUrl: downloadUrl,
      gameName: "Steam Patch",
      companyName: "Steam",
      sourceType: sourceType,
      patchLookupKey: patchLookupKey,
      expiresAt: expiresAt,
      serverBaseUrl: serverBaseUrl,
      authToken: taskToken,
      authUserId: taskUserId,
      expectedSha256: expectedSha256.isEmpty ? null : expectedSha256,
    );
    final tmp = resume?.file ?? File("$dir${Platform.pathSeparator}.patch_${task.fileKey}$ext");
    if (resume != null) {
      task.entityFingerprint = resume.task.entityFingerprint;
      task.streamPrefix = resume.task.streamPrefix;
      task._pendingAriaCheck = resume.task._pendingAriaCheck;
      task._filledThrough = resume.task._filledThrough;
      task._controlDigest = resume.task._controlDigest;
      task._useDart = resume.task._useDart;
      task.receivedBytes = resume.task.receivedBytes;
      task.totalBytes = resume.task.totalBytes;
      task.progress = resume.task.progress;
    }
    _patchInjections[appId] = task;
    String? patchExtractDir;
    String? patchBackupDir;
    Future<void> cleanupPatchTempDirs() async {
      for (final path in [patchExtractDir, patchBackupDir]) {
        if (path == null) continue;
        try {
          await Directory(path).delete(recursive: true);
        } on FileSystemException catch (error) {
          _logTaskEvent(
            'patch.cleanup',
            '补丁暂存目录清理未完成',
            task,
            level: LogLevel.warning,
            fields: {'code': error.osError?.errorCode},
          );
        }
      }
    }

    try {
      if (previous != null && resume == null) await _discardPatchFiles(previous.file);
      String? verifiedDigest;
      final known = _preparedPatches[cacheKey];
      final wanted = expectedSha256.isEmpty ? known : expectedSha256;
      if (resume == null && wanted != null && await preparedFile.exists()) {
        await preparedFile.rename(tmp.path);
        final hash = await _patchDigest(tmp, task, PatchStage.checkingCache, onProgress);
        if (hash == wanted) verifiedDigest = hash;
      }
      if (_stopped(task)) throw StateError('补丁任务已停止');
      if (verifiedDigest == null) {
        _preparedPatches.remove(cacheKey);
        task.state = DownloadStatus.downloading;
        _onDownloadStarted();
        onProgress?.call(const PatchProgress(PatchStage.downloading));
        final updates = onProgress == null
            ? null
            : _controller.stream.listen((_) {
                if (task._awaitingChoice || task._probe == null) return;
                if (task.state == DownloadStatus.downloading ||
                    task.state == DownloadStatus.retrying) {
                  onProgress(
                    PatchProgress(
                      task.checkedBytes != null
                          ? PatchStage.hashing
                          : task.state == DownloadStatus.retrying
                          ? PatchStage.retrying
                          : PatchStage.downloading,
                      received: task.checkedBytes ?? task.receivedBytes,
                      total: task.totalBytes,
                      speed: task.speedBytesPerSecond,
                    ),
                  );
                }
              });
        try {
          await _download(task, tmp);
        } finally {
          await updates?.cancel();
        }
      }
      if (_stopped(task)) throw StateError('补丁任务已停止');

      final archiveStage = verifiedDigest == null
          ? PatchStage.readingArchive
          : PatchStage.readingCachedArchive;
      onProgress?.call(PatchProgress(archiveStage));
      final exe = await _getSevenZipPath();
      if (_stopped(task)) throw StateError('补丁任务已停止');
      final files = <String>[];
      await _inspectArchive(
        exe,
        tmp.path,
        task: task,
        onEntry: inspectOnly == null
            ? null
            : (path, directory) {
                if (!directory) files.add(path);
                if (files.length > 30000) throw const ArchiveSafetyException('补丁清单过大，请手动配置');
              },
      );
      if (inspectOnly != null || expectedSha256.isNotEmpty) {
        final digest =
            verifiedDigest ??
            (task.digestVerified
                ? task.expectedSha256!
                : await _patchDigest(tmp, task, PatchStage.hashing, onProgress));
        if (_stopped(task)) throw StateError('补丁任务已停止');
        if (expectedSha256.isNotEmpty && digest != expectedSha256) {
          throw const ArchiveSafetyException('补丁文件与配置时不同，请管理员重新核对规则');
        }
        if (inspectOnly != null) {
          await tmp.rename(preparedFile.path);
          _preparedPatches[cacheKey] = digest;
          await inspectOnly(digest, files);
          return (null, null);
        }
      }
      final installTree = await SafeFileTree.open(installDir);
      String destDir = installTree.root;
      if (targetDir != null && targetDir.isNotEmpty) {
        await installTree.ensureDirectory(targetDir);
        destDir = await installTree.checkedPath(targetDir);
      }

      if (_stopped(task)) throw StateError('补丁任务已停止');
      task.state = DownloadStatus.extracting;
      onProgress?.call(const PatchProgress(PatchStage.extracting));

      final tmpExtract = (await Directory(dir).createTemp(".patch_ext_")).path;
      patchExtractDir = tmpExtract;
      LoggerService().debug('patch extract: start');
      await Directory(tmpExtract).create(recursive: true);
      await _runTool(
        exe,
        ["x", "-y", "-p-", "-bsp1", "-o$tmpExtract", "--", tmp.path],
        timeout: 1800,
        task: task,
        onProgress: (p) {
          onProgress?.call(PatchProgress(PatchStage.extracting, extractedFraction: p));
        },
      );
      if (_stopped(task)) throw StateError('补丁任务已停止');
      LoggerService().debug('patch extract: finished');
      final extractedTree = await SafeFileTree.open(tmpExtract);
      await extractedTree.entries();
      String sourceDir = extractedTree.root;
      if (patchDir != null && patchDir.isNotEmpty) {
        String pd;
        try {
          pd = await extractedTree.checkedPath(patchDir);
        } catch (e) {
          return ("补丁源目录非法: $patchDir", null);
        }
        if (await Directory(pd).exists()) {
          sourceDir = pd;
        } else {
          return ("补丁源目录不存在: $patchDir（请检查压缩包内容）", null);
        }
      }
      final backupDir = (await Directory(dir).createTemp(".patch_backup_")).path;
      patchBackupDir = backupDir;
      await Directory(backupDir).create(recursive: true);
      await installTree.checkRoot();
      if (targetDir != null && targetDir.isNotEmpty) {
        await installTree.checkedPath(targetDir);
      }
      onProgress?.call(const PatchProgress(PatchStage.installing));
      await _copyMergeWithRollback(task, sourceDir, destDir, backupDir);
      task.state = DownloadStatus.done;
      _preparedPatches.remove(cacheKey);
      return (null, destDir);
    } on ArchiveRollbackException catch (error) {
      patchBackupDir = null;
      task.state = DownloadStatus.failed;
      return (error.toString(), null);
    } catch (error) {
      if (_stopped(task)) {
        return (task.state == DownloadStatus.paused ? '已暂停' : '已取消', null);
      }
      return ('$error', null);
    } finally {
      try {
        await cleanupPatchTempDirs();
        if (inspectOnly == null &&
            (task.state == DownloadStatus.paused ||
                task.state.transferring &&
                    task.supportsResume &&
                    !task.digestVerified &&
                    (task.streamPrefix ||
                        await File('${tmp.path}.aria2').exists() ||
                        await _parallelDownloadStateFile(tmp).exists()))) {
          task.downloadUrl = '';
          task.authToken = null;
          task._probe = null;
          _pausedPatches[appId] = _PausedPatch(resumeKey, tmp, task);
        } else {
          await _discardPatchFiles(tmp);
        }
      } finally {
        _patchInjections.remove(appId);
        NotificationService().cancel(task.notificationId);
        _onDownloadEnded();
      }
    }
  }

  Future<String> _patchDigest(
    File file,
    DownloadTask task,
    PatchStage stage,
    void Function(PatchProgress)? onProgress,
  ) async {
    final total = await file.length();
    var received = 0;
    final interval = Stopwatch()..start();
    onProgress?.call(PatchProgress(stage, total: total));
    final chunks = file.openRead().map((chunk) {
      if (_stopped(task)) throw StateError('补丁任务已停止');
      received += chunk.length;
      if (received == total || interval.elapsedMilliseconds >= 200) {
        onProgress?.call(PatchProgress(stage, received: received, total: total));
        interval.reset();
      }
      return chunk;
    });
    return (await sha256.bind(chunks).first).toString();
  }
}
