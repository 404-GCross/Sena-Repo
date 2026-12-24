part of '../download_service.dart';

class _Aria2DownloadTarget {
  final String url;
  final int? totalBytes;

  _Aria2DownloadTarget({required this.url, required this.totalBytes});
}

class _Aria2AttemptResult {
  final bool success;
  final bool stopped;
  final bool retryWithLowerSplit;
  final bool processStarted;
  final int? statusCode;
  final int receivedBytes;

  const _Aria2AttemptResult.succeeded()
    : success = true,
      stopped = false,
      retryWithLowerSplit = false,
      processStarted = true,
      statusCode = null,
      receivedBytes = 0;

  const _Aria2AttemptResult.stopped()
    : success = false,
      stopped = true,
      retryWithLowerSplit = false,
      processStarted = true,
      statusCode = null,
      receivedBytes = 0;

  const _Aria2AttemptResult.failed({
    required this.retryWithLowerSplit,
    required this.processStarted,
    this.statusCode,
    this.receivedBytes = 0,
  }) : success = false,
       stopped = false;
}

extension _Aria2Engine on DownloadService {
  String? _aria2AssetPath() {
    if (Platform.isWindows) return "assets/binaries/aria2c.exe";
    if (Platform.isLinux) return "assets/binaries/aria2c";
    if (Platform.isAndroid) return "assets/binaries/aria2c";
    return null;
  }

  String? _aria2FallbackAssetPath() {
    if (Platform.isWindows) {
      return "assets/binaries/aria2/windows-x64/aria2c.exe";
    }
    if (Platform.isLinux) return "assets/binaries/aria2/linux-x64/aria2c";
    if (Platform.isAndroid) {
      return "assets/binaries/aria2/android-aarch64/aria2c";
    }
    return null;
  }

  String _aria2FileName() => Platform.isWindows ? "aria2c.exe" : "aria2c";

  Future<ByteData?> _loadAria2Asset() async {
    for (final asset in [_aria2AssetPath(), _aria2FallbackAssetPath()]) {
      if (asset == null) continue;
      try {
        final data = await rootBundle.load(asset);
        LoggerService().info("aria2 asset loaded: $asset size=${data.lengthInBytes}");
        return data;
      } catch (_) {}
    }
    return null;
  }

  Future<String?> _getAria2Path() async {
    if (_aria2Path != null) return _aria2Path;
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isAndroid) {
      return null;
    }

    final data = await _loadAria2Asset();
    if (data == null) {
      LoggerService().warn("aria2 asset unavailable for platform=${Platform.operatingSystem}");
      return null;
    }

    final supportDir = await getApplicationSupportDirectory();
    final platformDir = Directory(
      "${supportDir.path}${Platform.pathSeparator}aria2"
      "${Platform.pathSeparator}${Platform.operatingSystem}",
    );
    await platformDir.create(recursive: true);
    final dest = File("${platformDir.path}${Platform.pathSeparator}${_aria2FileName()}");
    final assetBytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);

    var shouldWrite = !await dest.exists();
    if (!shouldWrite) {
      try {
        shouldWrite = await dest.length() != assetBytes.length;
      } catch (_) {
        shouldWrite = true;
      }
    }
    Future<void> installAsset() async {
      await dest.writeAsBytes(assetBytes, flush: true);
    }

    Future<void> chmodExecutable() async {
      if (!Platform.isLinux && !Platform.isAndroid) return;
      try {
        await Process.run(Platform.isAndroid ? "/system/bin/chmod" : "chmod", ["+x", dest.path]);
      } catch (_) {}
    }

    if (shouldWrite) await installAsset();
    await chmodExecutable();

    if (!await _checkAria2(dest.path)) {
      await installAsset();
      await chmodExecutable();
      if (!await _checkAria2(dest.path)) {
        LoggerService().warn("aria2 binary check failed: ${dest.path}");
        return null;
      }
    }

    _aria2Path = dest.path;
    return _aria2Path;
  }

  Future<bool> _checkAria2(String path) async {
    try {
      final invocation = _externalToolInvocation(path, ["--version"]);
      final result = await Process.run(
        invocation.$1,
        invocation.$2,
      ).timeout(const Duration(seconds: 5));
      final output = "${result.stdout}${result.stderr}";
      return result.exitCode == 0 && output.contains("aria2 version");
    } catch (e) {
      LoggerService().warn("aria2 version check failed", e);
      return false;
    }
  }

  (String, List<String>) _externalToolInvocation(String exe, List<String> args) {
    if (!Platform.isAndroid) return (exe, args);
    return ("/system/bin/linker64", [exe, ...args]);
  }

  Future<String?> _androidAria2CaCertificatePath(String aria2) async {
    if (!Platform.isAndroid) return null;
    final certDir = Directory("/system/etc/security/cacerts");
    if (!await certDir.exists()) {
      LoggerService().warn("Android CA directory not found for aria2");
      return null;
    }

    final files = <File>[];
    await for (final entry in certDir.list()) {
      if (entry is File) files.add(entry);
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    if (files.isEmpty) {
      LoggerService().warn("Android CA directory is empty for aria2");
      return null;
    }

    final output = File("${File(aria2).parent.path}${Platform.pathSeparator}ca-certificates.pem");
    IOSink? sink;
    try {
      sink = output.openWrite(mode: FileMode.write);
      for (final file in files) {
        sink.add(await file.readAsBytes());
        sink.add(const Utf8Encoder().convert("\n"));
      }
      await sink.flush();
      await sink.close();
      return output.path;
    } catch (e) {
      LoggerService().warn("Android CA bundle setup failed for aria2", e);
      return null;
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
    }
  }

  bool _canUseAria2Download(DownloadTask t) {
    final uri = Uri.tryParse(t.downloadUrl);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return false;
    if (uri.path.contains("/api/download/signed/")) return true;
    if (RegExp(r"(^|/)api/").hasMatch(uri.path)) {
      LoggerService().info(
        "aria2 download skipped: authenticated api url "
        "target=${_downloadLogTarget(uri)}",
      );
      return false;
    }
    return true;
  }

  String _downloadUserAgentForTask(DownloadTask t) {
    if (_normalizedSourceType(t) == "openlist") {
      return _browserDownloadUserAgent;
    }
    return _downloadUserAgent;
  }

  String _downloadUserAgentProfile(DownloadTask t) =>
      _normalizedSourceType(t) == "openlist" ? "browser" : "sena";

  List<int> _aria2SplitCandidates(DownloadTask t) {
    if (t._etag == null) return const [1];
    if (_normalizedSourceType(t) != "openlist") {
      return const [_parallelDownloadMaxParts];
    }
    if (t.totalBytes > 0 && t.totalBytes < _parallelDownloadMinSize) {
      return const [1];
    }
    return _openListAria2SplitCandidates;
  }

  bool _shouldRetryAria2WithLowerSplit(DownloadTask t, int split) =>
      _normalizedSourceType(t) == "openlist" && split > 1;

  Future<_Aria2DownloadTarget?> _resolveAria2DownloadTarget(DownloadTask t) async {
    final client = http.Client();
    _trackTaskClient(t, client);
    Uri? finalUri;
    try {
      final resp = await _sendDownloadRequest(t, client, t.downloadUrl, {
        "Range": "bytes=0-0",
        "User-Agent": _downloadUserAgentForTask(t),
      }, onFinalUri: (uri) => finalUri = uri);
      final statusCode = resp.statusCode;
      final total = resp.statusCode == 206
          ? _parseContentRangeTotal(resp.headers["content-range"])
          : resp.contentLength;
      LoggerService().info(
        "aria2 target resolved: status=$statusCode "
        "ua=${_downloadUserAgentProfile(t)} "
        "target=${finalUri == null ? "-" : _downloadLogTarget(finalUri!)} "
        "contentLength=${resp.contentLength ?? 0} "
        "contentRange=${resp.headers["content-range"] ?? "-"} "
        "total=${total ?? 0}",
      );
      if (statusCode != 200) {
        await resp.stream.drain<void>();
      }
      if (statusCode == 401 || statusCode == 403) {
        throw DownloadHttpException(
          statusCode,
          "aria2 target probe HTTP $statusCode",
          retryAfterSeconds: _retryAfterSeconds(resp.headers["retry-after"]),
        );
      }
      if (statusCode != 200 && statusCode != 206) return null;
      final uri = finalUri;
      if (uri == null) return null;
      return _Aria2DownloadTarget(
        url: uri.toString(),
        totalBytes: total != null && total > 0 ? total : null,
      );
    } on DownloadHttpException {
      rethrow;
    } catch (e) {
      LoggerService().warn("aria2 target resolve failed", e);
      return null;
    } finally {
      client.close();
      _untrackTaskClient(t, client);
    }
  }

  Future<bool> _attemptAria2(DownloadTask t, File dest) async {
    if (!_canUseAria2Download(t)) return false;

    final aria2 = await _getAria2Path();
    if (aria2 == null) return false;

    await dest.parent.create(recursive: true);
    final target = await _resolveAria2DownloadTarget(t);
    if (_stopped(t)) return true;
    if (target == null && _normalizedSourceType(t) == "openlist") {
      LoggerService().info("aria2 download skipped: source=openlist final target unavailable");
      return false;
    }
    final aria2Url = target?.url ?? t.downloadUrl;
    final totalHint = t.totalBytes > 0 ? t.totalBytes : target?.totalBytes;
    if (totalHint != null && totalHint > 0) {
      t.totalBytes = totalHint;
    }

    final splitCandidates = _aria2SplitCandidates(t);
    for (var index = 0; index < splitCandidates.length; index++) {
      final split = splitCandidates[index];
      final result = await _runAria2Download(
        t,
        dest,
        aria2,
        aria2Url,
        split: split,
        attemptIndex: index,
        attemptCount: splitCandidates.length,
      );
      if (result.stopped) return true;
      if (result.success) {
        if (t._etag != null) {
          // The external process cannot expose each range response's ETag to Dart.
          final verified = await _resolveAria2DownloadTarget(t);
          if (verified == null || verified.totalBytes != await dest.length()) {
            t.entityFingerprint = null;
            throw DownloadHttpException(412, '无法核对已下载文件，重新下载');
          }
        }
        return true;
      }
      final hasLowerSplit = index < splitCandidates.length - 1;
      if (result.retryWithLowerSplit && hasLowerSplit) {
        LoggerService().warn(
          "aria2 download retrying with lower split: "
          "source=${_normalizedSourceType(t)} split=$split "
          "nextSplit=${splitCandidates[index + 1]} "
          "status=${result.statusCode ?? "-"} "
          "received=${result.receivedBytes}",
        );
        continue;
      }
      if (result.processStarted) {
        await _discardAria2Partial(t, dest);
      }
      return false;
    }
    return false;
  }

  Future<void> _discardAria2Partial(DownloadTask t, File dest) async {
    // A failed external downloader can leave a sparse file; it is not a contiguous prefix.
    LoggerService().warn("discard aria2 partial before Dart fallback");
    if (await dest.exists()) await dest.delete();
    await _deleteAria2ControlFile(dest);
    t.receivedBytes = 0;
    t.progress = 0.0;
  }

  Future<_Aria2AttemptResult> _runAria2Download(
    DownloadTask t,
    File dest,
    String aria2,
    String aria2Url, {
    required int split,
    required int attemptIndex,
    required int attemptCount,
  }) async {
    final args = await _aria2DownloadArgs(
      t,
      dest,
      aria2,
      aria2Url,
      split: split,
      userAgent: _downloadUserAgentForTask(t),
    );
    final invocation = _externalToolInvocation(aria2, args);
    LoggerService().info(
      "aria2 download started: platform=${Platform.operatingSystem} "
      "source=${_normalizedSourceType(t)} split=$split "
      "attempt=${attemptIndex + 1}/$attemptCount "
      "ua=${_downloadUserAgentProfile(t)} exe=${invocation.$1} "
      "args=${_redactAria2Args(invocation.$2)}",
    );

    final Process proc;
    try {
      proc = await Process.start(invocation.$1, invocation.$2);
    } catch (e, stackTrace) {
      LoggerService().warn("aria2 process start failed", e, stackTrace);
      return _Aria2AttemptResult.failed(
        retryWithLowerSplit: false,
        processStarted: false,
        receivedBytes: t.receivedBytes,
      );
    }

    t.processes.attach(proc, stopped: _stopped(t));
    t.headersReceived = true;
    final startedAt = DateTime.now();
    var lastUiEmit = DateTime.fromMillisecondsSinceEpoch(0);
    var lastStateSave = DateTime.now();
    final uiEmitIntervalMs = Platform.isAndroid ? 500 : 250;
    final stateSaveIntervalMs = Platform.isAndroid ? 5000 : 2000;
    const notificationIntervalMs = 5000;
    final stdoutBytes = <int>[];
    final stderrBytes = <int>[];

    void appendOutput(List<int> target, List<int> chunk) {
      final remaining = 8192 - target.length;
      if (remaining <= 0) return;
      target.addAll(chunk.take(remaining));
    }

    void updateProgress({bool force = false}) {
      final now = DateTime.now();
      if (force || now.difference(lastUiEmit).inMilliseconds >= uiEmitIntervalMs) {
        lastUiEmit = now;
        _emit(save: false);
      }
      if (now.difference(lastStateSave).inMilliseconds >= stateSaveIntervalMs) {
        lastStateSave = now;
        _saveTasks();
      }
      final notifyElapsed = now.difference(t._lastNotifyTime).inMilliseconds;
      if (force || notifyElapsed >= notificationIntervalMs) {
        t._lastNotifyTime = now;
        NotificationService().showDownloadProgress(
          id: t.gameId,
          gameName: t.gameName,
          progress: t.progress,
          receivedBytes: t.receivedBytes,
          totalBytes: t.totalBytes,
        );
      }
    }

    final progressReader = Aria2ProgressReader();
    final stdoutSub = proc.stdout.listen((d) {
      appendOutput(stdoutBytes, d);
      final sample = progressReader.add(d);
      if (sample == null || _stopped(t)) return;
      t.receivedBytes = sample.received;
      if (t.totalBytes <= 0) t.totalBytes = sample.total;
      t.speedBytesPerSecond = sample.speed;
      t.progress = t.totalBytes > 0
          ? (sample.received / t.totalBytes).clamp(0.0, 1.0).toDouble()
          : 0;
      updateProgress();
    });
    final stderrSub = proc.stderr.listen((d) => appendOutput(stderrBytes, d));
    var exited = false;
    var exitCode = -1;
    unawaited(
      proc.exitCode.then((code) {
        exitCode = code;
        exited = true;
      }),
    );

    try {
      try {
        await proc.stdin.close();
      } catch (_) {}
      updateProgress(force: true);

      while (!exited) {
        if (_stopped(t)) {
          proc.kill();
          await proc.exitCode.timeout(
            const Duration(seconds: 5),
            onTimeout: () {
              proc.kill(ProcessSignal.sigkill);
              return proc.exitCode;
            },
          );
          return const _Aria2AttemptResult.stopped();
        }
        await Future.delayed(const Duration(milliseconds: 500));
        updateProgress();
      }

      await stdoutSub.cancel();
      await stderrSub.cancel();
      updateProgress(force: true);
      if (_stopped(t)) return const _Aria2AttemptResult.stopped();

      if (exitCode != 0) {
        final summary = _aria2OutputSummary(stdoutBytes, stderrBytes);
        final statusCode = _parseAria2HttpStatus(summary);
        final fileSize = await dest.exists() ? await dest.length() : 0;
        if (fileSize > 0) {
          t.receivedBytes = fileSize;
          if (t.totalBytes > 0) {
            t.progress = (fileSize / t.totalBytes).clamp(0.0, 1.0).toDouble();
          }
        }
        final retryWithLowerSplit = _shouldRetryAria2WithLowerSplit(t, split);
        LoggerService().warn(
          "aria2 download failed: source=${_normalizedSourceType(t)} "
          "split=$split exit=$exitCode "
          "status=${statusCode ?? "-"} received=$fileSize "
          "retryLower=$retryWithLowerSplit "
          "${summary.isEmpty ? "" : "summary=$summary"}",
        );
        if (!retryWithLowerSplit) await _deleteAria2ControlFile(dest);
        return _Aria2AttemptResult.failed(
          retryWithLowerSplit: retryWithLowerSplit,
          processStarted: true,
          statusCode: statusCode,
          receivedBytes: fileSize,
        );
      }

      final fileSize = await dest.exists() ? await dest.length() : 0;
      if (fileSize == 0) {
        final retryWithLowerSplit = _shouldRetryAria2WithLowerSplit(t, split);
        LoggerService().warn(
          "aria2 download empty: source=${_normalizedSourceType(t)} "
          "split=$split retryLower=$retryWithLowerSplit",
        );
        if (!retryWithLowerSplit) await _deleteAria2ControlFile(dest);
        return _Aria2AttemptResult.failed(
          retryWithLowerSplit: retryWithLowerSplit,
          processStarted: true,
          receivedBytes: 0,
        );
      }
      if (t.totalBytes > 0 && fileSize != t.totalBytes) {
        final retryWithLowerSplit = _shouldRetryAria2WithLowerSplit(t, split);
        LoggerService().warn(
          "aria2 download incomplete: source=${_normalizedSourceType(t)} "
          "split=$split expected=${t.totalBytes} actual=$fileSize "
          "retryLower=$retryWithLowerSplit",
        );
        t.receivedBytes = fileSize > t.totalBytes ? 0 : fileSize;
        if (fileSize > t.totalBytes) {
          try {
            await dest.delete();
          } catch (_) {}
          t.progress = 0.0;
        } else {
          t.progress = (fileSize / t.totalBytes).clamp(0.0, 1.0).toDouble();
        }
        if (!retryWithLowerSplit) await _deleteAria2ControlFile(dest);
        return _Aria2AttemptResult.failed(
          retryWithLowerSplit: retryWithLowerSplit,
          processStarted: true,
          receivedBytes: t.receivedBytes,
        );
      }
      t.receivedBytes = fileSize;
      if (t.totalBytes <= 0) t.totalBytes = fileSize;
      t.progress = 1.0;
      t.headersReceived = true;
      await _deleteParallelDownloadState(dest);
      await _deleteAria2ControlFile(dest);
      _emit();

      final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds.clamp(1, 1 << 31);
      final avgSpeed = (fileSize * 1000 / elapsedMs).round();
      LoggerService().info(
        "aria2 download completed: source=${_normalizedSourceType(t)} "
        "split=$split bytes=$fileSize elapsedMs=$elapsedMs avgSpeed=$avgSpeed",
      );
      return const _Aria2AttemptResult.succeeded();
    } finally {
      try {
        await stdoutSub.cancel();
      } catch (_) {}
      try {
        await stderrSub.cancel();
      } catch (_) {}
      t.processes.detach(proc);
    }
  }

  Future<List<String>> _aria2DownloadArgs(
    DownloadTask t,
    File dest,
    String aria2,
    String downloadUrl, {
    required int split,
    required String userAgent,
  }) async {
    final args = <String>[
      ...aria2HttpOnlyArguments,
      if (t._etag != null) '--header=If-Match: ${t._etag}',
      "--continue=${t._etag != null}",
      "--allow-overwrite=true",
      "--auto-file-renaming=false",
      "--file-allocation=none",
      "--max-tries=${t._etag == null ? 1 : 5}",
      "--retry-wait=2",
      "--timeout=${_downloadIdleTimeout.inSeconds}",
      "--connect-timeout=${_downloadConnectTimeout.inSeconds}",
      "--summary-interval=1",
      "--human-readable=false",
      "--enable-color=false",
      "--console-log-level=warn",
      "--show-console-readout=true",
      "--download-result=hide",
      "--user-agent=$userAgent",
      "--split=$split",
      "--max-connection-per-server=$split",
      "--dir=${dest.parent.path}",
      "--out=${_safeName(dest.path)}",
    ];
    String? caCertificate;
    if (Platform.isAndroid) {
      caCertificate = await _androidAria2CaCertificatePath(aria2);
      if (caCertificate == null) {
        LoggerService().warn(
          "aria2 Android CA bundle unavailable; retaining certificate verification",
        );
      }
    }
    args.addAll(aria2CertificateArguments(caCertificate));
    if (split > 1) {
      args.add("--min-split-size=32M");
      args.add("--stream-piece-selector=inorder");
    }
    final limitKbps = await downloadSpeedLimitKbps;
    if (limitKbps > 0) args.add("--max-download-limit=${limitKbps}K");
    args.add(downloadUrl);
    return args;
  }

  List<String> _redactAria2Args(List<String> args) {
    return args.map((arg) {
      final uri = Uri.tryParse(arg);
      if (uri != null && uri.hasScheme && uri.host.isNotEmpty) {
        return _downloadLogTarget(uri);
      }
      if (arg.toLowerCase().startsWith("--header=")) {
        return "--header=[REDACTED]";
      }
      if (arg.startsWith("--user-agent=")) {
        return arg == "--user-agent=$_browserDownloadUserAgent"
            ? "--user-agent=[browser]"
            : "--user-agent=[sena]";
      }
      return arg;
    }).toList();
  }

  String _aria2OutputSummary(List<int> stdoutBytes, List<int> stderrBytes) {
    final raw = utf8.decode([...stderrBytes, ...stdoutBytes], allowMalformed: true);
    final redacted = raw
        .replaceAll(RegExp(r"https?://\S+"), "[URL]")
        .replaceAll(RegExp(r"\s+"), " ")
        .trim();
    if (redacted.length <= 600) return redacted;
    return "${redacted.substring(0, 600)}...";
  }

  int? _parseAria2HttpStatus(String output) {
    final patterns = [
      RegExp(r"\bstatus=(\d{3})\b", caseSensitive: false),
      RegExp(r"\bHTTP(?:/\d(?:\.\d)?)?\s+(\d{3})\b", caseSensitive: false),
    ];
    for (final pattern in patterns) {
      final matches = pattern.allMatches(output).toList();
      if (matches.isNotEmpty) {
        return int.tryParse(matches.last.group(1)!);
      }
    }
    return null;
  }

  Future<void> _deleteAria2ControlFile(File dest) async {
    try {
      await File("${dest.path}.aria2").delete();
    } catch (_) {}
  }
}
