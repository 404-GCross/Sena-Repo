part of '../download_service.dart';

extension _Aria2Engine on DownloadService {
  Future<String?> _getAria2Path() async {
    if (_aria2Path != null) return _aria2Path;
    if (Platform.isMacOS) {
      final path = _macHelper('aria2c');
      if (!await _probeAria2(path)) return null;
      return _aria2Path = path;
    }
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isAndroid) return null;
    final exe = Platform.isWindows ? 'aria2c.exe' : 'aria2c';
    final target = Platform.isWindows
        ? 'windows-x64'
        : Platform.isAndroid
        ? 'android-aarch64'
        : 'linux-x64';
    ByteData? data;
    for (final asset in ['assets/binaries/$exe', 'assets/binaries/aria2/$target/$exe']) {
      try {
        data = await rootBundle.load(asset);
        break;
      } catch (_) {}
    }
    if (data == null) return null;
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/aria2/${Platform.operatingSystem}');
    await dir.create(recursive: true);
    final file = File('${dir.path}/$exe');
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final cached =
        await file.exists() &&
        await file.length() == bytes.length &&
        await sha256.bind(file.openRead()).first == sha256.convert(bytes);
    if (!cached) await file.writeAsBytes(bytes, flush: true);
    if (!Platform.isWindows) {
      await Process.run(Platform.isAndroid ? '/system/bin/chmod' : 'chmod', ['+x', file.path]);
    }
    if (!await _probeAria2(file.path)) return null;
    if (Platform.isAndroid) {
      final certs = Directory('/system/etc/security/cacerts');
      if (await certs.exists()) {
        final output = File('${dir.path}/ca-certificates.pem');
        final sink = output.openWrite();
        try {
          await for (final entry in certs.list()) {
            if (entry is File) {
              sink.add(await entry.readAsBytes());
              sink.writeln();
            }
          }
        } finally {
          await sink.close();
        }
        if (await output.length() > 0) _ariaCa = output.path;
      }
    }
    return _aria2Path = file.path;
  }

  Future<bool> _probeAria2(String path) async {
    final (exe, args) = _externalToolInvocation(path, ['--version']);
    final result = await Process.run(exe, args).timeout(const Duration(seconds: 5));
    return result.exitCode == 0 && '${result.stdout}${result.stderr}'.contains('aria2 version');
  }

  (String, List<String>) _externalToolInvocation(String exe, List<String> args) {
    if (!Platform.isAndroid) return (exe, args);
    return ('/system/bin/linker64', [exe, ...args]);
  }

  bool _canUseAria2Download(DownloadTask t) {
    final uri = Uri.tryParse(t.downloadUrl);
    if (uri == null || serverOrigin(t.downloadUrl) == null) return false;
    return uri.path.contains('/api/download/signed/') || !RegExp(r'(^|/)api/').hasMatch(uri.path);
  }

  String _downloadUserAgentForTask(DownloadTask t) =>
      t.sourceType == 'openlist' ? _browserDownloadUserAgent : _downloadUserAgent;

  Future<bool> _attemptAria2(DownloadTask task, File dest, {required bool resume}) async {
    task.engine = 'Aria2';
    String? exe;
    try {
      exe = await (_ariaSetup ??= _getAria2Path());
    } catch (error) {
      LoggerService().warn('Aria2 初始化失败：${error.runtimeType}');
      _ariaSetup = null;
    }
    if (_stopped(task)) return true;
    final available =
        exe != null && _canUseAria2Download(task) && await _runAria2(task, dest, exe, resume);
    if (_stopped(task)) return true;
    if (!available) {
      if (task.sourceType == 'openlist' &&
          task.supportsResume &&
          await File('${dest.path}.aria2').exists() &&
          await dest.exists() &&
          await dest.length() > 0) {
        await _attemptOpenList(task, dest, sparse: true);
        return true;
      }
      if (resume || await dest.exists() && await dest.length() > 0) {
        await _restartOrPause(task, dest, 'Aria2 无法恢复原分片，使用备用引擎需要重新下载', useDart: true);
        if (_stopped(task)) return true;
      } else {
        await _deleteAria2ControlFile(dest);
      }
      _logTaskEvent('download.fallback', 'Aria2 不可用，准备使用 Dart', task);
      return false;
    }
    // A failed verification request must not turn a complete archive into a sparse prefix.
    task._pendingAriaCheck = true;
    task.phase = '正在复核文件版本';
    task._lastData = null;
    task.speedBytesPerSecond = 0;
    await _saveTasks();
    final verified = await _probeTarget(task);
    if (verified.fingerprint != task.entityFingerprint || verified.size != await dest.length()) {
      throw DownloadHttpException(412, '文件版本变化');
    }
    task._pendingAriaCheck = false;
    task.streamPrefix = true;
    return true;
  }

  Future<bool> _runAria2(DownloadTask t, File dest, String exe, bool resume) async {
    final budget = _transferBudget;
    final split = t.maxConnections;
    final invocation = _externalToolInvocation(exe, [
      ...aria2HttpOnlyArguments,
      ...aria2CertificateArguments(_ariaCa),
      '--header=If-Match: ${t._etag}',
      '--continue=$resume',
      if (resume && t._probe!.supportsHead) '--use-head=true',
      '--allow-overwrite=${!resume}',
      '--auto-file-renaming=false',
      '--file-allocation=none',
      '--auto-save-interval=1',
      '--stop-with-process=$pid',
      '--max-tries=1',
      '--timeout=${_downloadIdleTimeout.inSeconds}',
      '--connect-timeout=${_downloadConnectTimeout.inSeconds}',
      '--summary-interval=1',
      '--human-readable=false',
      '--enable-color=false',
      '--console-log-level=warn',
      '--show-console-readout=true',
      '--download-result=hide',
      '--user-agent=${_downloadUserAgentForTask(t)}',
      '--split=$split',
      '--max-connection-per-server=$split',
      '--min-split-size=${t.totalBytes >= 512 * 1024 * 1024 ? 32 : 8}M',
      // In-order selection repeatedly reopened overlapping tails on large HTTP files.
      '--stream-piece-selector=default',
      '--dir=${dest.parent.path}',
      if (budget > 0) '--max-download-limit=$budget',
      '--input-file=-',
    ]);
    _logTaskEvent(
      'download.aria2',
      '启动 Aria2',
      t,
      fields: {
        'resume': resume,
        'split': split,
        'limit': budget,
        'source': t.sourceType,
        if (Platform.isAndroid) 'parent_watch': 'getppid',
      },
    );
    final elapsed = Stopwatch()..start();
    final Process proc;
    try {
      proc = await Process.start(invocation.$1, invocation.$2);
    } on ProcessException catch (error) {
      _logTaskEvent('download.aria2_unavailable', '无法启动下载引擎', t, fields: {'code': error.errorCode});
      return false;
    }
    t.processes.attach(proc, stopped: _stopped(t));
    final statusPattern = RegExp(
      r'\b(?:status=|HTTP(?:/\d(?:\.\d)?)?\s+)(\d{3})\b',
      caseSensitive: false,
    );
    int? status;
    int? stopSignal;
    var parentChanged = false;
    var hiddenParent = false;
    final signalPattern = RegExp(r'SENA_STOP_SIGNAL=(1|2|15)\b');
    Future<void> consume(Stream<List<int>> stream) async {
      final reader = Aria2ProgressReader();
      var tail = '';
      await for (final bytes in stream) {
        final text = tail + utf8.decode(bytes, allowMalformed: true);
        for (final match in statusPattern.allMatches(text)) {
          status = int.tryParse(match[1]!);
        }
        if (text.contains('SENA_')) {
          if (!hiddenParent && text.contains('SENA_PARENT_PROC_HIDDEN')) {
            hiddenParent = true;
            _logTaskEvent('download.aria2_parent_hidden', '系统隐藏了宿主进程目录，父进程仍在运行', t);
          }
          if (text.contains('SENA_PARENT_CHANGED')) parentChanged = true;
          final signal = signalPattern.firstMatch(text);
          if (signal != null) stopSignal = int.parse(signal[1]!);
        }
        tail = text.substring(max(0, text.length - 48));
        final sample = reader.add(bytes);
        if (sample == null || _stopped(t)) continue;
        t.connections = reader.connections;
        t.headersReceived = true;
        if (sample.received > t.receivedBytes) {
          t._transferred += sample.received - t.receivedBytes;
          t._lastData = DateTime.now();
        }
        t.receivedBytes = sample.received;
        t.speedBytesPerSecond = sample.speed;
        t.progress = (t.receivedBytes / t.totalBytes).clamp(0.0, 1.0);
        _emit();
      }
    }

    final outputs = Future.wait([consume(proc.stdout), consume(proc.stderr)]);
    var budgetChanged = false;
    var stalled = false;
    Timer? forceStop;
    var exited = false;
    final monitor = Timer.periodic(const Duration(milliseconds: 250), (timer) {
      budgetChanged = budget != _transferBudget;
      stalled = t.idleSeconds >= _downloadIdleTimeout.inSeconds;
      if (!_stopped(t) && !budgetChanged && !stalled) return;
      timer.cancel();
      proc.kill();
      forceStop = Timer(const Duration(seconds: 5), () => proc.kill(ProcessSignal.sigkill));
    });
    try {
      // Keep signed URLs out of process listings. Only a parsed URI is written to stdin.
      proc.stdin.writeln(t._probe!.uri);
      proc.stdin.writeln('  out=${dest.uri.pathSegments.last}');
      await proc.stdin.close();
      final code = await proc.exitCode;
      exited = true;
      monitor.cancel();
      forceStop?.cancel();
      await outputs;
      if (!_stopped(t) && code == 0) {
        final size = await dest.exists() ? await dest.length() : 0;
        if (size == t.totalBytes && !await File('${dest.path}.aria2').exists()) {
          t._transferred += max(0, size - t.receivedBytes);
          t.receivedBytes = size;
          t.progress = 1;
          return true;
        }
      }
      final requested = _stopped(t) || budgetChanged;
      final reason = switch (code) {
        _ when _stopped(t) => t.status,
        _ when budgetChanged => 'bandwidth',
        _ when stalled => 'idle_timeout',
        _ when parentChanged => 'parent_changed',
        _ when stopSignal != null || code < 0 => 'signal',
        _ when (status ?? 0) >= 400 => 'http',
        2 => 'timeout',
        7 => 'unfinished',
        _ => 'engine',
      };
      _logTaskEvent(
        requested ? 'download.aria2_stopped' : 'download.aria2_failed',
        requested ? '已按任务要求停止 Aria2' : 'Aria2 下载中断',
        t,
        level: requested ? LogLevel.info : LogLevel.warning,
        fields: {
          'exit': code,
          'reason': reason,
          'status': status,
          'received': t.receivedBytes,
          'duration_ms': elapsed.elapsedMilliseconds,
          if (stopSignal != null || code < 0) 'signal': stopSignal ?? -code,
        },
      );
      if (_stopped(t)) return true;
      if (budgetChanged) throw _BandwidthChanged();
      if (stalled || code == 2) throw TimeoutException('Aria2 长时间无数据');
      if (code == 9) throw const FileSystemException('磁盘空间不足', '', OSError('No space', 28));
      if (status != null && status! >= 400) throw DownloadHttpException(status!, 'Aria2 请求失败');
      // Exit 7 can be a signal or a lost parent watch, not a failed HTTP request.
      if (code == 7 && t.sourceType == 'openlist') return false;
      if (code == 3) throw DownloadHttpException(404, '文件不存在');
      if (code == 24) throw DownloadHttpException(401, '下载授权过期');
      if (code == 8 || code == 10 || code == 11 || code == 22 || code == 28) {
        return false;
      }
      throw http.ClientException('Aria2 下载中断');
    } finally {
      monitor.cancel();
      forceStop?.cancel();
      if (!exited) {
        proc.kill();
        await proc.exitCode;
      }
      t.processes.detach(proc);
    }
  }

  Future<void> _deleteAria2ControlFile(File dest) => _deleteFileQuietly('${dest.path}.aria2');
}
