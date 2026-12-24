part of '../download_service.dart';

class _ParallelDownloadState {
  final int totalBytes;
  final List<_ParallelDownloadPart> parts;

  _ParallelDownloadState({required this.totalBytes, required this.parts});
}

class _ParallelDownloadPart {
  final int index;
  final int start;
  final int end;
  final String path;

  _ParallelDownloadPart({
    required this.index,
    required this.start,
    required this.end,
    required this.path,
  });

  int get length => end - start + 1;
}

class _ParallelDownloadProbe {
  final int totalBytes;

  _ParallelDownloadProbe({required this.totalBytes});
}

class _ParallelDownloadUnsupported implements Exception {
  final String message;

  _ParallelDownloadUnsupported(this.message);

  @override
  String toString() => message;
}

extension _ParallelEngine on DownloadService {
  File _parallelDownloadStateFile(File dest) => File("${dest.path}.parallel.json");

  Future<bool> _hasParallelDownloadState(File dest) async {
    final file = _parallelDownloadStateFile(dest);
    final tmp = File("${file.path}.tmp");
    return await file.exists() || await tmp.exists();
  }

  Future<List<_ParallelDownloadPart>> _parallelDownloadParts(File dest, int totalBytes) async {
    final state = await _readParallelDownloadState(dest);
    if (state != null && state.totalBytes == totalBytes) return state.parts;
    if (state != null) {
      await _deleteParallelDownloadState(dest);
    }

    final partSize = (totalBytes / _parallelDownloadMaxParts)
        .ceil()
        .clamp(_parallelDownloadMinPartSize, totalBytes)
        .toInt();
    final parts = <_ParallelDownloadPart>[];
    var start = 0;
    var index = 0;
    while (start < totalBytes) {
      final end = (start + partSize - 1).clamp(0, totalBytes - 1).toInt();
      parts.add(
        _ParallelDownloadPart(
          index: index,
          start: start,
          end: end,
          path: "${dest.path}.part_$index",
        ),
      );
      start = end + 1;
      index += 1;
    }
    await _writeParallelDownloadState(
      dest,
      _ParallelDownloadState(totalBytes: totalBytes, parts: parts),
    );
    return parts;
  }

  Future<_ParallelDownloadState?> _readParallelDownloadState(File dest) async {
    final file = _parallelDownloadStateFile(dest);
    if (!await file.exists()) return null;
    try {
      final data = Map<String, dynamic>.from(
        const JsonDecoder().convert(await file.readAsString()) as Map,
      );
      final totalBytes = data["totalBytes"];
      final rawParts = data["parts"];
      if (totalBytes is! int || rawParts is! List) return null;
      final parts = <_ParallelDownloadPart>[];
      for (final rawPart in rawParts) {
        final part = Map<String, dynamic>.from(rawPart as Map);
        if (part['index'] != parts.length || part['path'] != '${dest.path}.part_${parts.length}') {
          return null;
        }
        parts.add(
          _ParallelDownloadPart(
            index: part["index"] as int,
            start: part["start"] as int,
            end: part["end"] as int,
            path: part["path"] as String,
          ),
        );
      }
      return _ParallelDownloadState(totalBytes: totalBytes, parts: parts);
    } catch (e) {
      LoggerService().warn("parallel download state invalid: ${dest.path}", e);
      return null;
    }
  }

  Future<void> _writeParallelDownloadState(File dest, _ParallelDownloadState state) async {
    final file = _parallelDownloadStateFile(dest);
    final tmp = File("${file.path}.tmp");
    await tmp.writeAsString(
      const JsonEncoder().convert({
        "version": 1,
        "totalBytes": state.totalBytes,
        "parts": state.parts
            .map(
              (part) => {
                "index": part.index,
                "start": part.start,
                "end": part.end,
                "path": part.path,
              },
            )
            .toList(),
      }),
    );
    try {
      await file.delete();
    } catch (_) {}
    await tmp.rename(file.path);
  }

  Future<int> _parallelDownloadedBytesForParts(List<_ParallelDownloadPart> parts) async {
    var downloaded = 0;
    for (final part in parts) {
      final file = File(part.path);
      if (!await file.exists()) continue;
      final size = await file.length();
      if (size > part.length) {
        try {
          await file.delete();
        } catch (_) {}
        continue;
      }
      downloaded += size;
    }
    return downloaded;
  }

  Future<void> _deleteParallelPartFiles(File dest) async {
    try {
      final parent = dest.parent;
      if (!await parent.exists()) return;
      final prefix = "${dest.path}.part_";
      await for (final entry in parent.list()) {
        if (entry is File && entry.path.startsWith(prefix)) {
          try {
            await entry.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<void> _discardParallelDownloadState(File dest) async {
    LoggerService().warn("discard parallel download state: ${dest.path}");
    try {
      if (await dest.exists()) await dest.delete();
    } catch (e) {
      LoggerService().warn("discard stale parallel download file failed: $e");
    }
    await _deleteParallelDownloadState(dest);
  }

  Future<int> _salvageParallelPrefix(File dest, List<_ParallelDownloadPart> parts) async {
    IOSink? sink;
    var salvaged = 0;
    try {
      sink = dest.openWrite(mode: FileMode.write);
      final ordered = parts.toList()..sort((a, b) => a.start.compareTo(b.start));
      for (final part in ordered) {
        final file = File(part.path);
        if (!await file.exists()) break;
        final size = await file.length();
        if (size <= 0) break;
        if (size > part.length) {
          try {
            await file.delete();
          } catch (_) {}
          break;
        }
        await sink.addStream(file.openRead(0, size));
        salvaged += size;
        if (size < part.length) break;
      }
      await sink.flush();
      await sink.close();
      final actual = (await dest.exists()) ? await dest.length() : 0;
      if (actual != salvaged) {
        LoggerService().warn(
          "parallel prefix salvage size mismatch: expected=$salvaged actual=$actual",
        );
        return actual;
      }
      return salvaged;
    } catch (e) {
      LoggerService().warn("parallel prefix salvage failed: ${dest.path}", e);
      try {
        if (await dest.exists()) await dest.delete();
      } catch (_) {}
      return 0;
    } finally {
      try {
        await sink?.flush();
      } catch (_) {}
      try {
        await sink?.close();
      } catch (_) {}
    }
  }

  Future<void> _fallbackParallelToStream(
    DownloadTask t,
    File dest,
    List<_ParallelDownloadPart> parts,
    int totalBytes,
    String reason, [
    Object? error,
  ]) async {
    final salvaged = await _salvageParallelPrefix(dest, parts);
    await _deleteParallelDownloadState(dest);
    t.receivedBytes = salvaged;
    t.totalBytes = totalBytes;
    t.progress = totalBytes > 0 ? salvaged / totalBytes : 0.0;
    LoggerService().warn(
      "parallel download fallback to stream: source=${_normalizedSourceType(t)} "
      "reason=$reason salvaged=$salvaged total=$totalBytes",
      error,
    );
    _emit();
  }

  Future<void> _deleteParallelDownloadState(File dest) async {
    final file = _parallelDownloadStateFile(dest);
    try {
      await file.delete();
    } catch (_) {}
    try {
      await File("${file.path}.tmp").delete();
    } catch (_) {}
    await _deleteParallelPartFiles(dest);
  }

  Future<bool> _attemptParallel(DownloadTask t, File dest) async {
    final hasParallelState = await _hasParallelDownloadState(dest);
    if (await downloadSpeedLimitKbps > 0) return false;
    if (_normalizedSourceType(t) == "openlist") {
      if (hasParallelState) {
        final state = await _readParallelDownloadState(dest);
        if (state != null) {
          await _fallbackParallelToStream(
            t,
            dest,
            state.parts,
            state.totalBytes,
            "openlist-stream",
          );
        } else {
          await _discardParallelDownloadState(dest);
          t.receivedBytes = 0;
          t.totalBytes = 0;
          t.progress = 0.0;
        }
      }
      LoggerService().info("parallel download skipped: source=openlist mode=stream");
      return false;
    }
    if (t.receivedBytes > 0 && !hasParallelState) {
      return false;
    }

    final probe = await _probeParallelDownload(t);
    if (probe == null || probe.totalBytes < _parallelDownloadMinSize) {
      if (hasParallelState) {
        final state = await _readParallelDownloadState(dest);
        if (state != null) {
          await _fallbackParallelToStream(
            t,
            dest,
            state.parts,
            state.totalBytes,
            probe == null ? "probe-unavailable" : "file-too-small",
          );
        } else {
          await _discardParallelDownloadState(dest);
          t.receivedBytes = 0;
          t.totalBytes = 0;
          t.progress = 0.0;
        }
      }
      return false;
    }

    if (await dest.exists()) {
      try {
        await dest.delete();
      } catch (_) {}
    }

    final parts = await _parallelDownloadParts(dest, probe.totalBytes);
    var downloaded = await _parallelDownloadedBytesForParts(parts);
    if (downloaded >= probe.totalBytes) {
      await _mergeParallelParts(t, dest, parts, probe.totalBytes);
      return true;
    }

    t.headersReceived = true;
    t.totalBytes = probe.totalBytes;
    t.receivedBytes = downloaded;
    t.progress = downloaded / probe.totalBytes;
    _emit();

    var concurrency = _initialParallelConcurrency(parts.length);
    LoggerService().info(
      "parallel download started: source=${_normalizedSourceType(t)} "
      "parts=${parts.length} concurrency=$concurrency "
      "total=${probe.totalBytes} received=$downloaded",
    );

    final startedAt = DateTime.now();
    var rateLimitedAtOne = 0;
    var transientRetriesAtOne = 0;
    var lastTransientProgress = -1;
    var lastUiEmit = DateTime.fromMillisecondsSinceEpoch(0);
    var lastStateSave = DateTime.now();
    final uiEmitIntervalMs = Platform.isAndroid ? 500 : 250;
    final stateSaveIntervalMs = Platform.isAndroid ? 5000 : 2000;
    const notificationIntervalMs = 5000;

    void recordBytes(int bytes) {
      downloaded += bytes;
      t.receivedBytes = downloaded;
      final now = DateTime.now();
      final elapsed = now.difference(t._lastSpeedTime).inMilliseconds;
      if (elapsed >= 1000) {
        t.speedBytesPerSecond = ((downloaded - t._lastBytes) / elapsed * 1000).round();
        t._lastBytes = downloaded;
        t._lastSpeedTime = now;
      }
      t.progress = t.totalBytes > 0 ? downloaded / t.totalBytes : 0.0;

      if (now.difference(lastUiEmit).inMilliseconds >= uiEmitIntervalMs) {
        lastUiEmit = now;
        _emit(save: false);
      }
      if (now.difference(lastStateSave).inMilliseconds >= stateSaveIntervalMs) {
        lastStateSave = now;
        _saveTasks();
      }
      final notifyElapsed = now.difference(t._lastNotifyTime).inMilliseconds;
      if (notifyElapsed >= notificationIntervalMs) {
        t._lastNotifyTime = now;
        NotificationService().showDownloadProgress(
          id: t.gameId,
          gameName: t.gameName,
          progress: t.progress,
          receivedBytes: downloaded,
          totalBytes: t.totalBytes,
        );
      }
    }

    while (!_stopped(t)) {
      final pending = await _pendingParallelDownloadParts(parts);
      if (pending.isEmpty) break;
      final waveConcurrency = pending.length.clamp(1, concurrency).toInt();
      LoggerService().debug(
        "parallel download wave: source=${_normalizedSourceType(t)} "
        "concurrency=$waveConcurrency pending=${pending.length} "
        "received=$downloaded total=${t.totalBytes}",
      );

      try {
        await _downloadParallelWave(t, pending, waveConcurrency, recordBytes);
        rateLimitedAtOne = 0;
        transientRetriesAtOne = 0;
        lastTransientProgress = downloaded;
      } on _ParallelDownloadUnsupported catch (e) {
        LoggerService().warn("parallel download unsupported; fallback to stream", e);
        await _fallbackParallelToStream(t, dest, parts, probe.totalBytes, "unsupported", e);
        return false;
      } on DownloadHttpException catch (e) {
        downloaded = await _parallelDownloadedBytesForParts(parts);
        _updateParallelProgress(t, downloaded, probe.totalBytes);
        if (_isAdaptiveParallelStatus(e.statusCode)) {
          final nextConcurrency = _reduceParallelConcurrency(concurrency);
          if (nextConcurrency < concurrency) {
            LoggerService().warn(
              "parallel download throttled: source=${_normalizedSourceType(t)} "
              "status=${e.statusCode} concurrency=$concurrency -> $nextConcurrency "
              "received=$downloaded total=${probe.totalBytes}",
            );
            concurrency = nextConcurrency;
            await Future.delayed(_adaptiveParallelRetryDelay(e));
            continue;
          }
          if (e.statusCode == 429) {
            rateLimitedAtOne += 1;
            if (rateLimitedAtOne <= _parallelDownloadMax429RetriesAtOne) {
              LoggerService().warn(
                "parallel download rate limited at concurrency=1; retrying "
                "$rateLimitedAtOne/$_parallelDownloadMax429RetriesAtOne "
                "received=$downloaded total=${probe.totalBytes}",
                e,
              );
              await Future.delayed(_adaptiveParallelRetryDelay(e));
              continue;
            }
          }
          await _fallbackParallelToStream(
            t,
            dest,
            parts,
            probe.totalBytes,
            "http-${e.statusCode}",
            e,
          );
          return false;
        }
        rethrow;
      } on TimeoutException catch (e) {
        downloaded = await _parallelDownloadedBytesForParts(parts);
        _updateParallelProgress(t, downloaded, probe.totalBytes);
        final nextConcurrency = _reduceParallelConcurrency(concurrency);
        if (nextConcurrency < concurrency) {
          LoggerService().warn(
            "parallel download timeout; reducing concurrency: "
            "$concurrency -> $nextConcurrency",
            e,
          );
          concurrency = nextConcurrency;
          await Future.delayed(const Duration(seconds: 1));
          continue;
        }
        if (downloaded > lastTransientProgress) {
          transientRetriesAtOne = 0;
          lastTransientProgress = downloaded;
        }
        transientRetriesAtOne += 1;
        if (transientRetriesAtOne <= _parallelDownloadMaxTransientRetriesAtOne) {
          LoggerService().warn(
            "parallel download timeout at concurrency=1; retrying "
            "$transientRetriesAtOne/$_parallelDownloadMaxTransientRetriesAtOne",
            e,
          );
          await Future.delayed(const Duration(milliseconds: 1200));
          continue;
        }
        LoggerService().warn("parallel download timeout; fallback to stream", e);
        await _fallbackParallelToStream(t, dest, parts, probe.totalBytes, "timeout", e);
        return false;
      } on SocketException catch (e) {
        downloaded = await _parallelDownloadedBytesForParts(parts);
        _updateParallelProgress(t, downloaded, probe.totalBytes);
        final nextConcurrency = _reduceParallelConcurrency(concurrency);
        if (nextConcurrency < concurrency) {
          LoggerService().warn(
            "parallel download socket error; reducing concurrency: "
            "$concurrency -> $nextConcurrency",
            e,
          );
          concurrency = nextConcurrency;
          await Future.delayed(const Duration(seconds: 1));
          continue;
        }
        if (downloaded > lastTransientProgress) {
          transientRetriesAtOne = 0;
          lastTransientProgress = downloaded;
        }
        transientRetriesAtOne += 1;
        if (transientRetriesAtOne <= _parallelDownloadMaxTransientRetriesAtOne) {
          LoggerService().warn(
            "parallel download socket error at concurrency=1; retrying "
            "$transientRetriesAtOne/$_parallelDownloadMaxTransientRetriesAtOne",
            e,
          );
          await Future.delayed(const Duration(milliseconds: 1200));
          continue;
        }
        LoggerService().warn("parallel download socket error; fallback to stream", e);
        await _fallbackParallelToStream(t, dest, parts, probe.totalBytes, "socket", e);
        return false;
      } on http.ClientException catch (e) {
        downloaded = await _parallelDownloadedBytesForParts(parts);
        _updateParallelProgress(t, downloaded, probe.totalBytes);
        final nextConcurrency = _reduceParallelConcurrency(concurrency);
        if (nextConcurrency < concurrency) {
          LoggerService().warn(
            "parallel download client error; reducing concurrency: "
            "$concurrency -> $nextConcurrency",
            e,
          );
          concurrency = nextConcurrency;
          await Future.delayed(const Duration(seconds: 1));
          continue;
        }
        if (downloaded > lastTransientProgress) {
          transientRetriesAtOne = 0;
          lastTransientProgress = downloaded;
        }
        transientRetriesAtOne += 1;
        if (transientRetriesAtOne <= _parallelDownloadMaxTransientRetriesAtOne) {
          LoggerService().warn(
            "parallel download client error at concurrency=1; retrying "
            "$transientRetriesAtOne/$_parallelDownloadMaxTransientRetriesAtOne",
            e,
          );
          await Future.delayed(const Duration(milliseconds: 1200));
          continue;
        }
        LoggerService().warn("parallel download client error; fallback to stream", e);
        await _fallbackParallelToStream(t, dest, parts, probe.totalBytes, "client", e);
        return false;
      }
    }

    if (_stopped(t)) {
      await _saveTasks();
      return true;
    }

    downloaded = await _parallelDownloadedBytesForParts(parts);
    if (downloaded != probe.totalBytes) {
      throw http.ClientException(
        "parallel download incomplete: expected=${probe.totalBytes} actual=$downloaded",
      );
    }

    await _mergeParallelParts(t, dest, parts, probe.totalBytes);
    final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds.clamp(1, 1 << 31);
    final avgSpeed = (probe.totalBytes * 1000 / elapsedMs).round();
    LoggerService().info(
      "parallel download completed: bytes=${probe.totalBytes} "
      "elapsedMs=$elapsedMs avgSpeed=$avgSpeed parts=${parts.length}",
    );
    return true;
  }

  String _normalizedSourceType(DownloadTask t) {
    final sourceType = t.sourceType.trim().toLowerCase();
    return sourceType.isEmpty ? "local" : sourceType;
  }

  int _initialParallelConcurrency(int partCount) {
    return partCount.clamp(1, _parallelDownloadMaxParts).toInt();
  }

  int _reduceParallelConcurrency(int current) {
    if (current <= 1) return 1;
    final next = current ~/ 2;
    return next < 1 ? 1 : next;
  }

  bool _isAdaptiveParallelStatus(int statusCode) =>
      const {403, 429, 500, 502, 503, 504}.contains(statusCode);

  Duration _adaptiveParallelRetryDelay(DownloadHttpException error) {
    final seconds = error.retryAfterSeconds ?? (error.statusCode == 429 ? 2 : 1);
    return Duration(seconds: seconds.clamp(1, 30).toInt());
  }

  void _updateParallelProgress(DownloadTask t, int downloaded, int totalBytes) {
    t.headersReceived = true;
    t.totalBytes = totalBytes;
    t.receivedBytes = downloaded;
    t.progress = totalBytes > 0 ? downloaded / totalBytes : 0.0;
    _emit(save: false);
  }

  Future<List<_ParallelDownloadPart>> _pendingParallelDownloadParts(
    List<_ParallelDownloadPart> parts,
  ) async {
    final pending = <_ParallelDownloadPart>[];
    for (final part in parts) {
      final file = File(part.path);
      final existing = await file.exists() ? await file.length() : 0;
      if (existing >= part.length) continue;
      pending.add(part);
    }
    return pending;
  }

  Future<void> _downloadParallelWave(
    DownloadTask t,
    List<_ParallelDownloadPart> pending,
    int concurrency,
    void Function(int bytes) onBytes,
  ) async {
    var nextIndex = 0;
    var stopScheduling = false;
    Object? firstError;
    StackTrace? firstStackTrace;

    Future<void> worker() async {
      while (!_stopped(t) && !stopScheduling) {
        final index = nextIndex;
        if (index >= pending.length) return;
        nextIndex += 1;
        try {
          await _downloadParallelPart(t, pending[index], onBytes);
        } catch (e, stackTrace) {
          stopScheduling = true;
          firstError ??= e;
          firstStackTrace ??= stackTrace;
          _closeTaskClients(t);
          return;
        }
      }
    }

    final workerCount = pending.length.clamp(0, concurrency).toInt();
    if (workerCount <= 0) return;
    await Future.wait(List.generate(workerCount, (_) => worker()));
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStackTrace ?? StackTrace.current);
    }
  }

  Future<_ParallelDownloadProbe?> _probeParallelDownload(DownloadTask t) async {
    if (_normalizedSourceType(t) == "openlist") {
      return _probeParallelDownloadWithHead(t);
    }

    final client = http.Client();
    _trackTaskClient(t, client);
    try {
      final resp = await _sendDownloadRequest(t, client, t.downloadUrl, {"Range": "bytes=0-0"});
      LoggerService().debug(
        "parallel probe response: status=${resp.statusCode} "
        "contentLength=${resp.contentLength ?? 0} "
        "contentRange=${resp.headers["content-range"] ?? "-"} "
        "acceptRanges=${resp.headers["accept-ranges"] ?? "-"}",
      );
      if (resp.statusCode != 206) {
        await resp.stream.drain<void>();
        return null;
      }
      await resp.stream.drain<void>();
      final total = _parseContentRangeTotal(resp.headers["content-range"]);
      if (total == null || total <= 0) return null;
      return _ParallelDownloadProbe(totalBytes: total);
    } finally {
      client.close();
      _untrackTaskClient(t, client);
    }
  }

  Future<_ParallelDownloadProbe?> _probeParallelDownloadWithHead(DownloadTask t) async {
    final client = http.Client();
    _trackTaskClient(t, client);
    try {
      final resp = await _sendDownloadRequest(t, client, t.downloadUrl, const {}, method: "HEAD");
      final contentLength = resp.contentLength ?? 0;
      final acceptRanges = resp.headers["accept-ranges"] ?? "";
      LoggerService().debug(
        "parallel head probe response: source=${_normalizedSourceType(t)} "
        "status=${resp.statusCode} contentLength=$contentLength "
        "acceptRanges=${acceptRanges.isEmpty ? "-" : acceptRanges}",
      );
      await resp.stream.drain<void>();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        LoggerService().info(
          "parallel download skipped: source=${_normalizedSourceType(t)} "
          "headStatus=${resp.statusCode}",
        );
        return null;
      }
      if (!acceptRanges.toLowerCase().contains("bytes")) {
        LoggerService().info(
          "parallel download skipped: source=${_normalizedSourceType(t)} "
          "acceptRanges=${acceptRanges.isEmpty ? "-" : acceptRanges}",
        );
        return null;
      }
      if (contentLength <= 0) {
        LoggerService().info(
          "parallel download skipped: source=${_normalizedSourceType(t)} "
          "contentLength=$contentLength",
        );
        return null;
      }
      return _ParallelDownloadProbe(totalBytes: contentLength);
    } finally {
      client.close();
      _untrackTaskClient(t, client);
    }
  }

  int? _parseContentRangeTotal(String? value) {
    if (value == null) return null;
    final match = RegExp(r"^bytes\s+\d+-\d+/(\d+)$").firstMatch(value.trim());
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  bool _validStreamRange(String? value, int start, int total) {
    final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(value ?? '');
    return match != null &&
        total > 0 &&
        int.tryParse(match[1]!) == start &&
        int.tryParse(match[2]!) == total - 1 &&
        int.tryParse(match[3]!) == total;
  }

  Future<void> _downloadParallelPart(
    DownloadTask t,
    _ParallelDownloadPart part,
    void Function(int bytes) onBytes,
  ) async {
    final file = File(part.path);
    var existing = await file.exists() ? await file.length() : 0;
    if (existing > part.length) {
      try {
        await file.delete();
      } catch (_) {}
      existing = 0;
    }
    if (existing == part.length) return;

    final client = http.Client();
    _trackTaskClient(t, client);
    IOSink? sink;
    try {
      final start = part.start + existing;
      final resp = await _sendDownloadRequest(t, client, t.downloadUrl, {
        "Range": "bytes=$start-${part.end}",
      });
      if (resp.statusCode == 416 && existing == part.length) return;
      if (resp.statusCode != 206) {
        if (resp.statusCode == 200) {
          throw _ParallelDownloadUnsupported("range ignored for part=${part.index}");
        }
        throw DownloadHttpException(
          resp.statusCode,
          "parallel part ${part.index} failed: HTTP ${resp.statusCode}",
          retryAfterSeconds: _retryAfterSeconds(resp.headers["retry-after"]),
        );
      }

      final contentRange = resp.headers["content-range"];
      if (!_contentRangeMatchesPart(contentRange, start, part.end)) {
        throw _ParallelDownloadUnsupported(
          "unexpected content range for part=${part.index}: $contentRange",
        );
      }

      sink = file.openWrite(mode: existing > 0 ? FileMode.append : FileMode.write);
      await for (final chunk in resp.stream.timeout(
        _downloadIdleTimeout,
        onTimeout: (sink) {
          sink.addError(TimeoutException("下载连接长时间没有收到数据", _downloadIdleTimeout));
        },
      )) {
        if (_stopped(t)) return;
        sink.add(chunk);
        onBytes(chunk.length);
      }
      await sink.flush();
      await sink.close();

      final actual = await file.length();
      if (actual != part.length) {
        throw http.ClientException(
          "parallel part ${part.index} incomplete: expected=${part.length} actual=$actual",
        );
      }
    } finally {
      try {
        await sink?.flush();
      } catch (_) {}
      try {
        await sink?.close();
      } catch (_) {}
      client.close();
      _untrackTaskClient(t, client);
    }
  }

  bool _contentRangeMatchesPart(String? value, int start, int end) {
    if (value == null) return false;
    final match = RegExp(r"^bytes\s+(\d+)-(\d+)/(\d+)$").firstMatch(value.trim());
    if (match == null) return false;
    return int.tryParse(match.group(1)!) == start && int.tryParse(match.group(2)!) == end;
  }

  Future<void> _mergeParallelParts(
    DownloadTask t,
    File dest,
    List<_ParallelDownloadPart> parts,
    int totalBytes,
  ) async {
    IOSink? sink;
    try {
      sink = dest.openWrite(mode: FileMode.write);
      for (final part in parts) {
        if (_stopped(t)) return;
        final file = File(part.path);
        if (!await file.exists() || await file.length() != part.length) {
          throw http.ClientException("parallel part ${part.index} missing before merge");
        }
        await sink.addStream(file.openRead());
      }
      await sink.flush();
      await sink.close();
      final size = await dest.length();
      if (size != totalBytes) {
        throw http.ClientException("parallel merge incomplete: expected=$totalBytes actual=$size");
      }
      t.receivedBytes = size;
      t.totalBytes = totalBytes;
      t.progress = 1.0;
      _emit();
      await _deleteParallelDownloadState(dest);
    } finally {
      try {
        await sink?.flush();
      } catch (_) {}
      try {
        await sink?.close();
      } catch (_) {}
    }
  }
}
