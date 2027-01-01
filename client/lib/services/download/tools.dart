part of '../download_service.dart';

extension _ToolLocator on DownloadService {
  String _macHelper(String name) =>
      '${File(Platform.resolvedExecutable).parent.parent.path}/Helpers/$name';

  Future<int?> _get7zaVersion(String path) async {
    try {
      final r = await Process.run(
        Platform.isAndroid ? "/system/bin/linker64" : path,
        Platform.isAndroid ? [path] : [],
      ).timeout(const Duration(seconds: 3));
      return sevenZipVersion("${r.stdout}${r.stderr}");
    } catch (_) {
      return null;
    }
  }

  Future<String> _getSevenZipPath() async {
    if (_extractorFailure != null) {
      throw Exception("解压组件与设备不兼容：$_extractorFailure");
    }
    if (_sevenZipPath != null) return _sevenZipPath!;

    if (Platform.isMacOS) {
      final path = _macHelper('7zz');
      await _verifyExtractorRuns(path);
      return _sevenZipPath = path;
    }

    final dir = await getApplicationSupportDirectory();
    final exeName = Platform.isWindows ? "7z.exe" : "7zz";
    final dest = File("${dir.path}/$exeName");

    if (await dest.exists()) {
      final v = await _get7zaVersion(dest.path);
      if (v == null || v < minimumSevenZipVersion) {
        LoggerService().warn(
          "Bundled 7zz cache invalid; replacing from assets: version=${v ?? "unknown"}",
        );
        try {
          await dest.delete();
        } catch (_) {}
        try {
          await File("${dir.path}/7z.dll").delete();
        } catch (_) {}
      }
      // Also clean up old 7za from previous versions
      try {
        await File("${dir.path}/7za.exe").delete();
      } catch (_) {}
      try {
        await File("${dir.path}/7za.dll").delete();
      } catch (_) {}
    }

    if (!await dest.exists()) {
      // Extract from bundled assets
      bool ok = false;
      try {
        LoggerService().info("Loading 7zz from assets: assets/binaries/$exeName");
        final data = await rootBundle.load("assets/binaries/$exeName");
        LoggerService().info("7zz size from assets: ${data.buffer.lengthInBytes} bytes");
        await dest.writeAsBytes(data.buffer.asUint8List());
        // 7z.dll (Windows only — full format support incl. RAR)
        if (Platform.isWindows) {
          try {
            final dll = await rootBundle.load("assets/binaries/7z.dll");
            await File("${dir.path}/7z.dll").writeAsBytes(dll.buffer.asUint8List());
          } catch (_) {}
        }
        if (Platform.isLinux || Platform.isAndroid) {
          try {
            await Process.run(Platform.isAndroid ? "/system/bin/chmod" : "chmod", [
              "+x",
              dest.path,
            ]);
          } catch (_) {}
        }
        final version = await _get7zaVersion(dest.path);
        if (version == null || version < minimumSevenZipVersion) {
          throw Exception("解压组件校验失败");
        }
        if (await dest.exists()) ok = true;
      } catch (e, stackTrace) {
        LoggerService().warn("Bundled 7zz setup failed", e, stackTrace);
        try {
          await dest.delete();
        } catch (_) {}
      }

      if (!ok && Platform.isAndroid) {
        throw Exception("解压组件校验失败，请重新安装应用");
      }

      if (!ok && Platform.isLinux) {
        final systemExe = await _findSystemSevenZip();
        if (systemExe != null) {
          LoggerService().info("Using system 7-Zip: $systemExe");
          _sevenZipPath = systemExe;
          return _sevenZipPath!;
        }
      }

      // Download fallback
      if (!ok && !Platform.isAndroid && onSetupNeeded != null && !_userSkippedSetup) {
        if (!await onSetupNeeded!()) {
          _userSkippedSetup = true;
          throw Exception("需要 7-Zip 才能解压。请安装后再试。");
        }
        await _downloadBinary(dest, dir.path);
      }

      if (!await dest.exists()) {
        throw Exception("解压组件未就绪。请将 $exeName 放到 ${dir.path}");
      }
    }

    _sevenZipPath = dest.path;
    try {
      await _verifyExtractorRuns(_sevenZipPath!);
    } catch (e) {
      if (Platform.isLinux) {
        final systemExe = await _findSystemSevenZip();
        if (systemExe != null) {
          LoggerService().warn("bundled 7zz failed self-check; using system 7z: $systemExe");
          _sevenZipPath = systemExe;
          _extractorFailure = null;
          return systemExe;
        }
      }
      rethrow;
    }
    return _sevenZipPath!;
  }

  /// Verify the bundled 7zz can actually run on this device (wrong page size,
  /// missing libc++, corrupted asset). Cached after the first success.
  Future<void> _verifyExtractorRuns(String path) async {
    if (_extractorProbeOk == path) return;
    try {
      final result = await Process.run(
        Platform.isAndroid ? "/system/bin/linker64" : path,
        Platform.isAndroid ? [path, "i"] : ["i"],
      ).timeout(const Duration(seconds: 8));
      final output = "${result.stdout}${result.stderr}";
      if (result.exitCode != 0 || !isSupportedSevenZip(output)) {
        throw Exception(
          "解压组件与设备不兼容：exit=${result.exitCode} "
          "${_firstLine(output)}",
        );
      }
      _extractorProbeOk = path;
      _extractorFailure = null;
    } catch (e) {
      LoggerService().warn("extractor self-check failed: $path ($e)");
      _extractorFailure = _firstLine("$e");
      _sevenZipPath = null;
      _extractorProbeOk = null;
      throw Exception("解压组件与设备不兼容，请更新应用后重试");
    }
  }

  Future<String?> _findSystemSevenZip() async {
    for (final name in ["7zz", "7z"]) {
      final version = await _get7zaVersion(name);
      if (version != null && version >= minimumSevenZipVersion) return name;
    }
    return null;
  }

  Future<void> _downloadBinary(File dest, String dir) async {
    if (Platform.isWindows) {
      // Download installer, run silently, copy 7z.exe + 7z.dll
      final tmp = File("$dir/_7z_installer.exe");
      final client = http.Client();
      try {
        final resp = await client.send(
          http.Request("GET", Uri.parse(sevenZipDownloadUrl(windows: true))),
        );
        if (resp.statusCode != 200) throw Exception("HTTP ${resp.statusCode}");
        final sink = tmp.openWrite();
        await for (final c in resp.stream) {
          sink.add(c);
        }
        await sink.flush();
        await sink.close();
        await Process.run(tmp.path, ["/S"]);
        for (final d in ["C:/Program Files/7-Zip", r"C:\Program Files (x86)\7-Zip"]) {
          final src = File("$d/7z.exe");
          if (await src.exists()) {
            await src.copy(dest.path);
            try {
              await File("$d/7z.dll").copy("$dir/7z.dll");
            } catch (_) {}
            break;
          }
        }
        await tmp.delete();
      } finally {
        client.close();
      }
    } else {
      final architecture = await Process.run("uname", ["-m"]);
      final machine = "${architecture.stdout}".trim();
      if (architecture.exitCode != 0 || !["x86_64", "aarch64", "arm64"].contains(machine)) {
        throw Exception("不支持此设备的解压组件下载");
      }
      final tmp = File("$dir/_7z_dl");
      final client = http.Client();
      try {
        final resp = await client.send(
          http.Request(
            "GET",
            Uri.parse(sevenZipDownloadUrl(windows: false, arm64: machine != "x86_64")),
          ),
        );
        if (resp.statusCode != 200) throw Exception("HTTP ${resp.statusCode}");
        final sink = tmp.openWrite();
        await for (final c in resp.stream) {
          sink.add(c);
        }
        await sink.close();
        await Process.run("tar", ["-xf", tmp.path, "-C", dir]);
        await tmp.delete();
      } finally {
        client.close();
      }
    }
  }

  // ── core run loop ──
}
