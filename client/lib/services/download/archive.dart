part of '../download_service.dart';

class _ToolRunResult {
  final int exitCode;
  final String output;
  const _ToolRunResult({required this.exitCode, required this.output});

  bool get warned => exitCode != 0;
}

class _ToolFailure implements Exception {
  final int exitCode;
  final String raw;
  final String message;
  const _ToolFailure(this.exitCode, this.raw, this.message);

  @override
  String toString() => message;
}

extension _ArchiveInstaller on DownloadService {
  // ── extract (desktop only) ──

  Future<void> _inspectArchive(
    String exe,
    String filePath, {
    String? password,
    required DownloadTask task,
    void Function(String, bool)? onEntry,
  }) async {
    final listing = await _runTool(
      exe,
      [
        "l",
        "-slt",
        "-ba",
        "-bd",
        "-sccUTF-8",
        password == null ? "-p-" : "-p$password",
        "--",
        filePath,
      ],
      timeout: Platform.isAndroid ? 120 : 300,
      task: task,
      tolerateWarnings: false,
      completeListing: true,
    );
    validateArchiveListing(listing.output, onEntry: onEntry);
  }

  Future<void> _extract(
    String filePath,
    String outDir,
    String gameDir,
    void Function(double)? onProgress,
    String? password,
    DownloadTask task,
  ) async {
    void checkCancellation() {
      if (_stopped(task)) throw const ArchiveSafetyException("文件写入已取消");
    }

    checkCancellation();
    final String exe;
    try {
      exe = await _getSevenZipPath();
    } catch (e) {
      throw Exception("解压组件未就绪: $e");
    }
    var extractTimeout = 1800;
    try {
      extractTimeout = _extractTimeoutSeconds(await File(filePath).length());
    } catch (_) {}
    await _inspectArchive(exe, filePath, password: password, task: task);
    checkCancellation();
    final outputTree = await SafeFileTree.open(outDir);
    final finalDir = await outputTree.checkedPath(gameDir);
    final extractTempDir = (await Directory(outputTree.root).createTemp(".sena_tmp_")).path;
    try {
      final args = ["x", "-y", "-p-", "-sccUTF-8", "-o$extractTempDir", "--", filePath];
      if (password != null) {
        args.remove("-p-");
        args.insert(1, "-p$password");
      }
      // Skip integrity test on Android (saves time, verified during extraction)
      if (password == null && !Platform.isAndroid) {
        try {
          await _runTool(
            exe,
            ["t", "-y", "-p-", "-sccUTF-8", filePath],
            task: task,
            onProgress: onProgress,
            timeout: 300,
          );
        } catch (error) {
          checkCancellation();
          _logTaskEvent(
            'archive.test_fallback',
            '预检未通过，交由解压器核验（${error.runtimeType}）',
            task,
            level: LogLevel.warning,
          );
        }
      }
      LoggerService().info("extract command: exe=$exe args=${_redactToolArgs(args)}");
      late _ToolRunResult run;
      try {
        run = await _runTool(
          exe,
          args,
          task: task,
          onProgress: onProgress,
          timeout: extractTimeout,
        );
      } on _ToolFailure catch (e) {
        // A 4 KB/16 KB page mismatch or an arm64 multithreading bug can corrupt
        // decompression. Retrying the same file single-threaded is cheap next
        // to re-downloading several GB.
        if (!Platform.isAndroid || !_isArchiveIntegrityError(e.raw) || password != null) {
          rethrow;
        }
        LoggerService().warn(
          "extract failed with integrity error; retrying single-threaded: "
          "${_firstLine(e.raw)}",
        );
        try {
          await Directory(extractTempDir).delete(recursive: true);
        } catch (_) {}
        await Directory(extractTempDir).create(recursive: true);
        final singleThreaded = [...args.sublist(0, args.length - 2), "-mmt=1", "--", args.last];
        run = await _runTool(
          exe,
          singleThreaded,
          task: task,
          onProgress: onProgress,
          timeout: extractTimeout,
        );
      }
      final produced = await Directory(extractTempDir).list().isEmpty;
      if (produced) {
        throw Exception(
          run.warned
              ? "解压没有产生文件（7-Zip 退出码 ${run.exitCode}）：${_firstLine(run.output)}"
              : "解压没有产生任何文件，压缩包可能是空的",
        );
      }
      checkCancellation();
      final source = await archiveInstallSource(extractTempDir);
      await _publishInstall(() async {
        await outputTree.checkedPath(gameDir);
        checkCancellation();
        if (task.installRelative != null && await Directory(finalDir).exists()) {
          // A server-layout directory may also contain other installed versions or APKs.
          final backup = await Directory(outputTree.root).createTemp('.sena_backup_');
          var keepBackup = false;
          try {
            await copyTreeSafely(
              source,
              finalDir,
              backupDirectory: backup.path,
              isCancelled: () => _stopped(task),
              onCommitted: () => task.state = DownloadStatus.done,
            );
          } on ArchiveRollbackException {
            keepBackup = true;
            rethrow;
          } finally {
            if (!keepBackup) {
              try {
                await backup.delete(recursive: true);
              } catch (_) {}
            }
          }
          return;
        }
        await replaceDirectorySafely(
          source,
          finalDir,
          isCancelled: () => _stopped(task),
          onCommitted: () => task.state = DownloadStatus.done,
        );
      });
    } finally {
      // Clean up temp directory
      try {
        await Directory(extractTempDir).delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<void> _copyMergeWithRollback(
    DownloadTask task,
    String from,
    String to,
    String backupDir,
  ) => copyTreeSafely(
    from,
    to,
    backupDirectory: backupDir,
    isCancelled: () => _stopped(task),
    onCommitted: () => task.state = DownloadStatus.done,
  );

  List<String> _redactToolArgs(List<String> args) {
    return args.map((arg) => arg.startsWith("-p") && arg != "-p-" ? "-p***" : arg).toList();
  }

  /// 7-Zip writes UTF-8; `String.fromCharCodes` turned Chinese paths into mojibake.
  String _decodeToolOutput(List<int> bytes) {
    if (bytes.isEmpty) return "";
    try {
      return utf8.decode(bytes, allowMalformed: true).trim();
    } catch (_) {
      return String.fromCharCodes(bytes).trim();
    }
  }

  Future<_ToolRunResult> _runTool(
    String exe,
    List<String> args, {
    void Function(double)? onProgress,
    int timeout = 1800,
    required DownloadTask task,
    bool tolerateWarnings = true,
    bool completeListing = false,
  }) async {
    // Android: bypass noexec by using dynamic linker to load the ELF
    if (Platform.isAndroid) {
      args = [exe, ...args];
      exe = "/system/bin/linker64";
    }
    if (_stopped(task)) throw const ArchiveSafetyException('文件写入已取消');
    final proc = await Process.start(exe, args);
    task.processes.attach(proc, stopped: _stopped(task));
    try {
      await proc.stdin.close();
    } catch (_) {}

    // 7z usually writes progress to stderr, but some builds use stdout.
    final stderrChunks = <int>[];
    final stdoutChunks = <int>[];
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();
    var listingOverflow = false;
    void handleOutput(List<int> d, List<int> chunks) {
      final limit = completeListing && identical(chunks, stdoutChunks)
          ? maxArchiveListingBytes
          : 8192;
      if (completeListing && identical(chunks, stdoutChunks) && chunks.length + d.length > limit) {
        listingOverflow = true;
        proc.kill();
      }
      if (chunks.length < limit) chunks.addAll(d.take(limit - chunks.length));
      if (onProgress != null) {
        final s = _decodeToolOutput(d);
        final m = RegExp(r'\s+(\d+)%').firstMatch(s);
        if (m != null) {
          onProgress(int.parse(m.group(1)!) / 100.0);
        }
      }
    }

    final stderrSub = proc.stderr.listen(
      (d) {
        handleOutput(d, stderrChunks);
      },
      onDone: stderrDone.complete,
      onError: (Object error, StackTrace stack) {
        stderrDone.completeError(error, stack);
      },
    );
    final stdoutSub = proc.stdout.listen(
      (d) {
        handleOutput(d, stdoutChunks);
      },
      onDone: stdoutDone.complete,
      onError: (Object error, StackTrace stack) {
        stdoutDone.completeError(error, stack);
      },
    );

    // Wait with timeout
    int exitCode = -1;
    try {
      await Future.wait([
        proc.exitCode,
        stdoutDone.future,
        stderrDone.future,
      ]).timeout(Duration(seconds: timeout));
      exitCode = await proc.exitCode;
    } on TimeoutException {
      proc.kill(ProcessSignal.sigkill);
      await proc.exitCode;
      throw Exception("超时（${timeout}s）");
    } catch (e) {
      proc.kill(ProcessSignal.sigkill);
      await proc.exitCode;
      throw Exception("$e");
    } finally {
      task.processes.detach(proc);
      await Future.wait([stdoutSub.cancel(), stderrSub.cancel()]);
    }

    if (listingOverflow) {
      throw const ArchiveSafetyException("压缩包目录信息超过安全限制，拒绝解压");
    }
    final err = [
      _decodeToolOutput(stderrChunks),
      _decodeToolOutput(stdoutChunks),
    ].where((s) => s.isNotEmpty).join("\n");
    if (exitCode != 0 && !(tolerateWarnings && _isWarningExit(exitCode, err))) {
      final rawErr = err.isNotEmpty ? err : "exit code $exitCode";
      LoggerService().warn(
        "extract tool failed: exit=$exitCode args=${_redactToolArgs(args)} "
        "output=${rawErr.length > 2000 ? rawErr.substring(0, 2000) : rawErr}",
      );
      throw _ToolFailure(exitCode, rawErr, _formatToolError(rawErr));
    }
    if (exitCode == 1) {
      LoggerService().info(
        "extract tool finished with warnings: exit=1 "
        "output=${err.length > 2000 ? err.substring(0, 2000) : err}",
      );
    }
    return _ToolRunResult(
      exitCode: exitCode,
      output: completeListing ? utf8.decode(stdoutChunks) : err,
    );
  }

  /// 7-Zip exit 1 means warnings (timestamps, permissions, extra data) while
  /// the archive still extracted. Only a genuine archive/tool error is fatal.
  bool _isWarningExit(int code, String output) {
    if (code != 1) return false;
    final lower = output.toLowerCase();
    const fatal = [
      "data error",
      "crc failed",
      "crc error",
      "headers error",
      "cannot open",
      "can not open",
      "unexpected end",
      "is not archive",
      "no space left",
      "cannot allocate",
      "out of memory",
      "access is denied",
      "cannot create",
    ];
    return !fatal.any(lower.contains);
  }

  // ── helpers ──

  /// Strip path traversal sequences from a filename, keeping only the basename.
}
