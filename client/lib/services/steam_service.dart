/// Scans local Steam library for installed games.
/// PC-only feature (Windows / Linux).

import 'dart:async';
import "dart:convert";
import "dart:io";

import "package:file_picker/file_picker.dart";
import "logged_http.dart" as http;

import "api_client.dart";
import "api_response_utils.dart";
import "download_service.dart";
import 'archive_safety.dart';
import 'agent_service.dart';
import '../models/patch_progress.dart';
import '../models/log_models.dart';
import 'logger_service.dart';

class EmptyPatchRoot implements Exception {
  final int rootId;
  final String runId;
  final String message;
  EmptyPatchRoot(this.rootId, this.runId, this.message);
  @override
  String toString() => message;
}

class SteamGameInfo {
  final String appId;
  String name;
  final String installDir;

  SteamGameInfo({required this.appId, required this.name, required this.installDir});

  Map<String, dynamic> toJson() => {
        "app_id": appId,
        "name": name,
        "install_dir": installDir,
      };
}

class PatchMatch {
  final String appId;
  final String gameName;
  final String? steamName;
  final String installDir;
  final bool patchAvailable;
  final String? patchLookupKey;
  final String? patchFilename;
  final int patchSize;
  final String? patchDir;
  final String? targetDir;
  final String? label;
  final String? type;
  final String? sourceType;
  final String analysisMode;
  final String manifestStatus;
  final bool manifestReady;

  PatchMatch({
    required this.appId,
    required this.gameName,
    this.steamName,
    required this.installDir,
    required this.patchAvailable,
    this.patchLookupKey,
    this.patchFilename,
    this.patchSize = 0,
    this.patchDir,
    this.targetDir,
    this.label,
    this.type,
    this.sourceType,
    this.analysisMode = "auto",
    this.manifestStatus = "pending",
    this.manifestReady = false,
  });

  factory PatchMatch.fromJson(Map<String, dynamic> json) => PatchMatch(
        appId: json["app_id"] ?? "",
        gameName: json["game_name"] ?? "",
        installDir: json["install_dir"] ?? "",
        patchAvailable: json["patch_available"] ?? false,
        patchLookupKey: json["patch_lookup_key"] ?? json["lookup_key"] ?? json["patch_id"],
        patchFilename: json["patch_filename"],
        patchSize: json["patch_size"] ?? 0,
        patchDir: json["patch_dir"],
        targetDir: json["target_dir"],
        label: json["label"],
        type: json["type"],
        sourceType: json["source_type"],
        analysisMode: json["analysis_mode"] ?? "auto",
        manifestStatus: json["manifest_status"] ?? "pending",
        manifestReady: json["manifest_ready"] == true,
      );
}

class SteamService {
  /// Let user pick Steam steamapps directory.
  static Future<String?> pickSteamDir() async {
    final result = await FilePicker.platform.getDirectoryPath(
      dialogTitle: "选择 Steam steamapps 目录",
    );
    return result;
  }

  /// Scan a steamapps directory for installed games via appmanifest_*.acf files.
  static List<SteamGameInfo> scanInstalledGames(String steamappsDir) {
    final games = <SteamGameInfo>[];
    final dir = Directory(steamappsDir);
    if (!dir.existsSync()) return games;
    for (final entry in dir.listSync()) {
      if (entry is! File) continue;
      final name = entry.uri.pathSegments.last;
      if (!name.startsWith("appmanifest_") || !name.endsWith(".acf")) continue;
      try {
        final content = entry.readAsStringSync();
        final info = _parseAcf(content);
        if (info != null) games.add(info);
      } catch (_) {}
    }
    return games;
  }

  static SteamGameInfo? _parseAcf(String content) {
    final appId = _extractValue(content, "appid");
    final gameName = _extractValue(content, "name");
    final installDir = _extractValue(content, "installdir");
    if (appId == null || gameName == null || installDir == null) return null;
    return SteamGameInfo(appId: appId, name: gameName, installDir: installDir);
  }

  static String? _extractValue(String content, String key) {
    final regex = RegExp('"$key"\\s+"([^"]+)"');
    final match = regex.firstMatch(content);
    return match?.group(1);
  }

  /// Resolve Chinese game names for a list of AppIDs via server Steam API.
  static Future<Map<String, String>> resolveGameNames(
    ApiClient api, List<String> appids,
  ) async {
    final validId = RegExp(r'^[1-9][0-9]{0,9}$');
    final ids = appids
        .where((id) => validId.stringMatch(id) == id && int.parse(id) <= 4294967295)
        .toSet()
        .toList();
    final results = <String, String>{};
    for (var start = 0; start < ids.length; start += 100) {
      final batch = ids.skip(start).take(100).toList();
      try {
        final resp = await http.post(
          Uri.parse("${api.baseUrl}/api/steam/game-names"),
          headers: {"Content-Type": "application/json", ...api.headers},
          body: jsonEncode({"appids": batch}),
        ).timeout(const Duration(seconds: 65));
        if (resp.statusCode != 200) break;
        final names = Map<String, String>.from(jsonDecode(resp.body) as Map);
        for (final id in batch) {
          final name = names[id];
          if (name != null && name.trim().isNotEmpty) results[id] = name;
        }
      } catch (_) {
        break;
      }
    }
    return results;
  }

  /// Send scanned games to server for patch matching.
  static Future<List<PatchMatch>> checkPatches(
    ApiClient api, List<SteamGameInfo> games,
  ) async {
    final body = jsonEncode({"games": games.map((g) => g.toJson()).toList()});
    final resp = await http.post(
      Uri.parse("${api.baseUrl}/api/steam/scan"),
      headers: {"Content-Type": "application/json", ...api.headers},
      body: body,
    );
    if (resp.statusCode != 200) throw HttpException("Failed to check patches: ${resp.statusCode}");
    final List<dynamic> data = jsonDecode(resp.body);
    return data.map((j) => PatchMatch.fromJson(j as Map<String, dynamic>)).toList();
  }

  static String patchLookupKey({required String appId, String? file, String? lookupKey}) {
    if (lookupKey != null && lookupKey.isNotEmpty) return lookupKey;
    if (file != null && file.isNotEmpty && file.startsWith("sp_")) return file;
    if (appId.isNotEmpty && appId != "null" && appId != "None") return appId;
    return file ?? appId;
  }

  /// Update patch metadata in server's patches.json.
  static Future<void> updatePatch({
    required ApiClient api,
    required String appId,
    String? label,
    String? gameName,
    String? type,
    String? file,
    String? lookupKey,
    bool? locked,
  }) async {
    final body = <String, dynamic>{};
    if (label != null) body["label"] = label;
    if (gameName != null) body["game_name"] = gameName;
    if (type != null) body["type"] = type;
    if (appId.isNotEmpty && appId != "null" && appId != "None") body["app_id"] = appId;
    if (file != null && file.isNotEmpty) body["file"] = file;
    if (locked != null) body["locked"] = locked;
    if (body.isEmpty) return;
    final key = patchLookupKey(appId: appId, file: file, lookupKey: lookupKey);
    final resp = await http.put(
      Uri.parse("${api.baseUrl}/api/steam/patches/${Uri.encodeComponent(key)}"),
      headers: {"Content-Type": "application/json", ...api.headers},
      body: jsonEncode(body),
    );
    if (resp.statusCode != 200) throw HttpException("Failed to update patch: ${resp.statusCode}");
  }

  static Future<Map<String, dynamic>> getPatchTree(
    ApiClient api, {
    required String appId,
    String? file,
    String? lookupKey,
  }) async {
    final key = patchLookupKey(appId: appId, file: file, lookupKey: lookupKey);
    final resp = await http.get(
      Uri.parse("${api.baseUrl}/api/steam/patches/${Uri.encodeComponent(key)}/tree"),
      headers: api.headers,
    );
    if (resp.statusCode == 200) return jsonDecode(resp.body) as Map<String, dynamic>;
    throw HttpException("Failed to load patch tree: ${resp.statusCode}");
  }

  static Future<void> updatePatchManifest({
    required ApiClient api,
    required String appId,
    required String patchDir,
    required String targetDir,
    String? file,
    String? lookupKey,
  }) async {
    final key = patchLookupKey(appId: appId, file: file, lookupKey: lookupKey);
    final resp = await http.put(
      Uri.parse("${api.baseUrl}/api/steam/patches/${Uri.encodeComponent(key)}/manifest"),
      headers: {"Content-Type": "application/json", ...api.headers},
      body: jsonEncode({
        "patch_dir": patchDir,
        "target_dir": targetDir,
        if (appId.isNotEmpty && appId != "null" && appId != "None") "app_id": appId,
        if (file != null && file.isNotEmpty) "file": file,
      }),
    );
    if (resp.statusCode != 200) throw HttpException("Failed to update patch manifest: ${resp.statusCode}");
  }

  /// Trigger server-side patch directory scan.
  static Future<Map<String, dynamic>> scanPatches(ApiClient api, {String mode = "merge", EmptyPatchRoot? confirmed}) async {
    final uri = Uri.parse("${api.baseUrl}/api/steam/scan-patches")
        .replace(queryParameters: {"mode": mode, if (confirmed != null) ...{
          'confirm_empty_root': '${confirmed.rootId}', 'after_run': confirmed.runId}});
    final resp = await http.post(uri, headers: api.headers);
    if (resp.statusCode == 200) return jsonDecode(resp.body) as Map<String, dynamic>;
    final detail = tryDecodeJsonMap(resp.body)?['detail'];
    if (resp.statusCode == 409 && detail is Map && detail['code'] == 'empty_patch_root' &&
        detail['root_id'] is int && detail['run_id'] is String && detail['message'] is String) {
      throw EmptyPatchRoot(detail['root_id'], detail['run_id'], detail['message']);
    }
    throw ApiResponseException(detail is String ? detail : '补丁扫描失败（HTTP ${resp.statusCode}）');
  }

  /// Current patch scan progress reported by the server.
  static Future<Map<String, dynamic>> patchScanStatus(ApiClient api) async {
    final resp = await http.get(
      Uri.parse("${api.baseUrl}/api/steam/scan-patches/status"),
      headers: api.headers,
    );
    if (resp.statusCode == 200) return jsonDecode(resp.body) as Map<String, dynamic>;
    throw HttpException("Failed to read patch scan status: ${resp.statusCode}");
  }

  /// Ask the server for a short-lived signed URL so aria2 can fetch the patch
  /// without an Authorization header.
  static Future<({String url, int expiresAt, String sha256})> patchDownloadLink(
    ApiClient api,
    String lookupKey,
  ) async {
    final resp = await http.post(
      Uri.parse(
          "${api.baseUrl}/api/steam/patches/${Uri.encodeComponent(lookupKey)}/link"),
      headers: api.headers,
    );
    if (resp.statusCode != 200) {
      throw HttpException("Failed to create patch download link: ${resp.statusCode}");
    }
    final payload = jsonDecode(resp.body) as Map<String, dynamic>;
    final url = payload["url"]?.toString() ?? "";
    if (url.isEmpty) {
      throw HttpException("Server returned an empty patch download link");
    }
    return (
      url: url,
      sha256: payload['sha256']?.toString() ?? '',
      expiresAt: int.tryParse("${payload["expires_at"] ?? 0}") ?? 0,
    );
  }

  /// Re-scrape a single patch's app_id from Steam search.
  static Future<Map<String, dynamic>> rescrapePatch(
    ApiClient api,
    String lookupKey, {
    bool preview = false,
    String? requestKey,
  }) async {
    final uri = Uri.parse('${api.baseUrl}/api/steam/patches/${Uri.encodeComponent(lookupKey)}/rescrape')
        .replace(queryParameters:{if(preview)'preview':'true',if(requestKey!=null)'request_key':requestKey});
    final resp = await http.post(
      uri,
      headers: api.headers,
    );
    if (resp.statusCode == 200) return jsonDecode(resp.body) as Map<String, dynamic>;
    throw HttpException("Failed to rescrape patch: ${resp.statusCode}");
  }

  /// Batch re-scrape all patches' app_ids from Steam search.
  static Future<Map<String, dynamic>> rescrapeAllPatches(ApiClient api) async {
    final resp = await http.post(
      Uri.parse("${api.baseUrl}/api/steam/patches/rescrape-all"),
      headers: api.headers,
    );
    if (resp.statusCode == 200) return jsonDecode(resp.body) as Map<String, dynamic>;
    throw HttpException("Failed to rescrape all patches: ${resp.statusCode}");
  }

  /// List all indexed patches from server.
  static Future<Map<String, dynamic>> listPatches(ApiClient api) async {
    final resp = await http.get(Uri.parse("${api.baseUrl}/api/steam/patches"), headers: api.headers);
    if (resp.statusCode == 200) return jsonDecode(resp.body) as Map<String, dynamic>;
    throw HttpException("Failed to list patches: ${resp.statusCode}");
  }

  /// Fetch patch type keywords from server.
  static Future<Map<String, dynamic>> getTypeKeywords(ApiClient api) async {
    final resp = await http.get(Uri.parse("${api.baseUrl}/api/steam/patch-type-keywords"), headers: api.headers);
    if (resp.statusCode != 200) throw HttpException("Failed to load type keywords: ${resp.statusCode}");
    return jsonDecode(resp.body) as Map<String, dynamic>;
  }

  /// Save patch type keywords to server.
  static Future<void> saveTypeKeywords(ApiClient api, Map<String, dynamic> keywords) async {
    final resp = await http.put(
      Uri.parse("${api.baseUrl}/api/steam/patch-type-keywords"),
      headers: {"Content-Type": "application/json", ...api.headers},
      body: jsonEncode({"keywords": keywords}),
    );
    if (resp.statusCode != 200) throw HttpException("Failed to save type keywords: ${resp.statusCode}");
  }

  // ── Injection (delegates to DownloadService's proven pipeline) ──

  static Future<Map<String, dynamic>> configureLocalPatch(AgentService agent, PatchMatch match,
      FutureOr<String> installPath, void Function(PatchProgress) onProgress, {LoggerService? logger}) async {
    final log = logger ?? LoggerService();
    final origin = log.effectiveContext;
    final requestId = DownloadTask.newTaskId();
    final timer = Stopwatch()..start();
    PatchStage? stage;
    void record(LogLevel level, String event, String message, [Map<String, Object?> fields = const {}]) {
      log.record(level, 'patch.configure.$event', message, module: 'steam',
          visibility: LogVisibility.management, requestId: requestId, fields: fields, origin: origin);
    }
    void progress(PatchProgress update) {
      if (stage != update.stage) {
        stage = update.stage;
        record(LogLevel.info, 'stage', update.stage == PatchStage.readingArchive ? '下载完成，读取补丁清单' : update.stage.label);
      }
      onProgress(update);
    }
    record(LogLevel.info, 'start', '开始智能配置补丁', {
      'app_id': match.appId, 'patch_id': match.patchLookupKey,
      'file': match.patchFilename?.split(RegExp(r'[/\\]')).last.split('?').first,
      'source': match.sourceType ?? 'local',
    });
    try {
      progress(const PatchProgress(PatchStage.readingGame));
      final result = await _analyzePatch(agent, match, await installPath, requestId, progress);
      final confirmed = result['status'] == 'confirmed';
      final diagnostics = result['diagnostics'];
      record(confirmed ? LogLevel.info : LogLevel.warning, confirmed ? 'saved' : 'pending',
          result['message']?.toString() ?? (confirmed ? '复制规则已保存' : '未能确定唯一的复制规则。'), {
            'duration_ms': timer.elapsedMilliseconds,
            if (diagnostics is! Map) 'diagnostics': '服务端未提供判定明细',
            if (diagnostics is Map) ...{
              if (diagnostics['duration_ms'] is int) 'server_duration_ms': diagnostics['duration_ms'],
              for (final key in ['game_file_count', 'archive_file_count', 'candidate_count', 'model_called', 'tokens_used'])
                if (diagnostics[key] is int || diagnostics[key] is bool) key: diagnostics[key],
            },
          });
      return result;
    } catch (error) {
      final reason = log.failureReason(error);
      record(LogLevel.error, 'failed', '${stage?.label ?? '智能配置'}：$reason', {'duration_ms': timer.elapsedMilliseconds});
      rethrow;
    }
  }

  static Future<Map<String, dynamic>> _analyzePatch(AgentService agent, PatchMatch match,
      String installPath, String requestId, void Function(PatchProgress) onProgress) async {
    agent.checkSession();
    final tree = await SafeFileTree.open(installPath);
    final key = match.patchLookupKey;
    if (key == null || !key.startsWith('sp_')) throw StateError('请先建立补丁索引');
    final interval = Stopwatch()..start();
    final game = await tree.entries(limit: 30000, onCount: (count) {
      if (count == 1 || interval.elapsedMilliseconds >= 250) {
        onProgress(PatchProgress(PatchStage.readingGame, entries: count));
        interval.reset();
      }
    });
    agent.checkSession();
    final payload = {
      'app_id': match.appId,
      'game_files': game.where((e) => !e.directory).map((e) => e.relative).toList(),
      'game_dirs': game.where((e) => e.directory).map((e) => e.relative).toList(),
    };
    if ((match.sourceType ?? 'local') == 'local') {
      onProgress(PatchProgress.analysis(local: true));
      return agent.configurePatch(key, payload, requestId);
    }
    onProgress(const PatchProgress(PatchStage.requestingLink));
    final link = await patchDownloadLink(agent.api, key);
    agent.checkSession();
    Map<String,dynamic>? result;
    final (error, _) = await DownloadService().downloadPatch(appId: match.appId, downloadUrl: link.url, taskId: requestId,
        expiresAt: link.expiresAt, serverBaseUrl: agent.origin, patchLookupKey: key,
        patchFilename: match.patchFilename ?? 'patch.zip', installDir: installPath,
        onProgress: onProgress,
        sourceType: match.sourceType ?? 'local', inspectOnly: (digest, files) async {
          agent.checkSession();
          await tree.checkRoot();
          onProgress(PatchProgress.analysis(local: false));
          result = await agent.configurePatch(key, {
            ...payload, 'sha256':digest,'archive_files':files,
          }, requestId);
        });
    if (error != null) throw Exception(error);
    return result!;
  }

  /// Active injection DownloadService instances, keyed by appId.
  /// Kept here so pause/cancel can reach the same instance that is running the extraction.
  static final Map<String, DownloadService> _activeInjections = {};

  static void cancelInjection(String appId) {
    final svc = _activeInjections[appId];
    if (svc != null) {
      svc.cancelPatchInjection(appId);
    } else {
      // Fallback: create an instance to access static _patchInjections
      DownloadService().cancelPatchInjection(appId);
    }
    _activeInjections.remove(appId);
  }

  static void pauseInjection(String appId) {
    final svc = _activeInjections[appId];
    if (svc != null) {
      svc.pausePatchInjection(appId);
    } else {
      DownloadService().pausePatchInjection(appId);
    }
  }

  /// Resume a paused injection by restarting the download.
  /// The caller should re-invoke [injectPatch] with the same parameters.
  static void resumeInjection(String appId) {
    _activeInjections.remove(appId);
    // The UI re-calls injectPatch to restart
  }

  /// Download and inject a patch. Uses DownloadService's proven download+extract pipeline.
  /// [onProgress] receives download progress updates.
  static Future<Map<String, dynamic>> injectPatch({
    required String appId,
    required String downloadUrl,
    required String installDir,
    required String patchFilename,
    String? patchDir,
    String? targetDir,
    String? patchLookupKey,
    String sourceType = "local",
    int expiresAt = 0,
    String? serverBaseUrl,
    String expectedSha256 = '',
    void Function(PatchProgress)? onProgress,
  }) async {
    final svc = DownloadService();
    final logger = LoggerService();
    final origin = logger.effectiveContext;
    final taskId = DownloadTask.newTaskId();
    final timer = Stopwatch()..start();
    PatchStage? stage;
    void record(LogLevel level, String message) {
      logger.record(level, 'patch.inject', message, module: 'steam', origin: origin, taskId: taskId,
          fields: {'app_id': appId, 'patch_id': patchLookupKey, 'stage': stage?.name, 'duration_ms': timer.elapsedMilliseconds});
    }
    record(LogLevel.info, '开始注入补丁');
    _activeInjections[appId] = svc;
    try {
      final (error, outputDir) = await svc.downloadPatch(
        taskId: taskId,
        appId: appId,
        downloadUrl: downloadUrl,
        patchFilename: patchFilename,
        installDir: installDir,
        patchDir: patchDir,
        targetDir: targetDir,
        patchLookupKey: patchLookupKey,
        sourceType: sourceType,
        expiresAt: expiresAt,
        serverBaseUrl: serverBaseUrl,
        expectedSha256: expectedSha256,
        onProgress: (update) {
          stage = update.stage;
          onProgress?.call(update);
        },
      );
      if (error != null) {
        record(error == '已暂停' || error == '已取消' ? LogLevel.info : LogLevel.error,
            '${stage?.label ?? '准备注入'}：${logger.failureReason(error)}');
        return {"error": error};
      }
      record(LogLevel.info, '补丁已写入游戏目录');
      return {"stage": "done", "output": outputDir ?? installDir};
    } catch (error) {
      record(LogLevel.error, '${stage?.label ?? '准备注入'}：${logger.failureReason(error)}');
      rethrow;
    } finally {
      _activeInjections.remove(appId);
    }
  }

}
