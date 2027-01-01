import 'dart:convert';
import 'package:crypto/crypto.dart';

import "server_origin.dart";

String? resolveDownloadUrl(
  String? serverBaseUrl,
  String value, {
  required int gameId,
  required int versionId,
  String? patchLookupKey,
}) {
  final origin = serverOrigin(serverBaseUrl);
  if (origin == null || value.isEmpty || value.contains(RegExp(r'[\x00-\x1f\x7f\\]'))) return null;
  final uri = Uri.tryParse(value);
  if (uri == null || uri.hasFragment || uri.userInfo.isNotEmpty) return null;
  final relative = value.startsWith('/') && !value.startsWith('//');
  if (!relative && serverOrigin(value) == null) return null;

  // A TLS-terminating proxy can leave url_for pointing at the internal HTTP listener.
  // Reuse only this task's signed route, never an arbitrary upstream path.
  const prefix = '/api/download/signed/';
  if (uri.path.startsWith(prefix)) {
    final expected = patchLookupKey == null
        ? '$prefix$gameId/$versionId'
        : '${prefix}steam-patch/${Uri.encodeComponent(patchLookupKey)}';
    if (uri.path != expected) return null;
    try {
      final signatures = uri.queryParametersAll['signature'];
      if (signatures == null || signatures.length != 1 || signatures.single.trim().isEmpty) {
        return null;
      }
    } on FormatException {
      return null;
    }
    if (relative || uri.scheme == 'http' || origin.startsWith('https:')) {
      return '$origin$expected?${uri.query}';
    }
  }
  if (relative || (origin.startsWith('https:') && uri.scheme != 'https')) return null;
  return value;
}

String? downloadEntityFingerprint(Uri uri, String? etag, int? size) {
  if (size == null || size <= 0 || etag == null || !RegExp(r'^"[!#-~]+"$').hasMatch(etag)) return null;
  return sha256.convert(utf8.encode(jsonEncode([serverOrigin(uri.toString()), uri.path, etag, size]))).toString();
}

Uri? _legacySignedGame(Map<String, dynamic> saved) {
  final uri = Uri.tryParse(saved["downloadUrl"]?.toString() ?? "");
  if (uri == null ||
      serverOrigin(uri.toString()) == null ||
      uri.path !=
          "/api/download/signed/${saved['gameId']}/${saved['versionId']}" ||
      (uri.queryParameters["signature"] ?? "").isEmpty) {
    return null;
  }
  return uri;
}

String? restoredDownloadOrigin(Map<String, dynamic> saved) {
  if (saved["authScopeVersion"] == 1) {
    return serverOrigin(saved["serverBaseUrl"] as String?);
  }
  // Old tasks mistakenly persisted localhost; only a Sena signed URL identifies its server.
  return serverOrigin(_legacySignedGame(saved)?.toString());
}

int? restoredDownloadUserId(Map<String, dynamic> saved) {
  final value = saved["authScopeVersion"] == 1
      ? saved["authUserId"]
      : _legacySignedGame(saved)?.queryParameters["uid"];
  final id = int.tryParse(value?.toString() ?? "");
  return id != null && id > 0 ? id : null;
}
