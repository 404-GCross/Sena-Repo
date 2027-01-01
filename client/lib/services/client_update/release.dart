import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../utils/version.dart';
import '../logged_http.dart' as http;

const clientRepository = '404-GCross/Sena-Repo';
const clientCommit = String.fromEnvironment('SENA_COMMIT');
const clientChannels = {'release': '正式版', 'beta': '测试版', 'dev': '开发版'};
const clientSources = {'auto': '自动选择', 'github': 'GitHub 官方源', 'mirror': '镜像源'};
final _sha = RegExp(r'^[0-9a-f]{40}$');
final _tag = RegExp(r'^v\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$');

String clientChannel(String version) {
  if (version.startsWith('dev-') || version == 'dev') return 'dev';
  return version.split('+').first.contains('-') ? 'beta' : 'release';
}

class UpdateFailure implements Exception {
  final String message;
  const UpdateFailure(this.message);
  @override
  String toString() => message;
}

enum ClientPackage {
  apk('Android', 'APK'),
  dmg('macOS', 'DMG'),
  setup('Windows', '安装版'),
  zip('Windows', '便携版'),
  image('Linux', 'AppImage'),
  tar('Linux', '压缩包'),
  deb('Linux', 'DEB'),
  rpm('Linux', 'RPM');

  const ClientPackage(this.system, this.label);
  final String system;
  final String label;

  String filename(String version, String arch) {
    final prefix = 'Sena-Repo_${system}_$version';
    return switch (this) {
      apk => '${prefix}_universal.apk',
      dmg => '${prefix}_universal.dmg',
      setup => '${prefix}_${arch}_Setup.exe',
      zip => '${prefix}_$arch.zip',
      image => '${prefix}_$arch.AppImage',
      tar => '${prefix}_$arch.tar.gz',
      deb || rpm => '${prefix}_$arch.$name',
    };
  }
}

class ClientBuild {
  const ClientBuild(
    this.package,
    this.arch, {
    this.commit = clientCommit,
    this.version = appVersion,
    this.androidCode,
  });
  final ClientPackage package;
  final String arch;
  final String commit;
  final String version;
  final int? androidCode;
  String get label => '${package.system} · $arch · ${package.label}';
}

class ClientRelease {
  const ClientRelease({
    required this.channel,
    required this.version,
    required this.commit,
    required this.published,
    required this.notes,
    required this.filename,
    required this.size,
    required this.digest,
    required this.current,
    this.blocked,
    this.androidCode,
  });
  final String channel, version, commit, notes, filename, digest;
  final DateTime published;
  final int size;
  final int? androidCode;
  final bool current;
  final String? blocked;
  bool get available => !current && blocked == null;
  String get id => '$channel:$commit:$digest';
  String get tag => channel == 'dev' ? 'dev-release' : version;
  Uri get url => Uri.https('github.com', '/$clientRepository/releases/download/$tag/$filename');
}

class ClientReleaseCatalog {
  ClientReleaseCatalog({http.Client Function()? client}) : _client = client ?? http.Client.new;
  final http.Client Function() _client;

  Future<dynamic> _get(String path) async {
    final client = _client();
    try {
      final uri = Uri.parse('https://api.github.com/repos/$clientRepository/$path');
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll({
          'Accept': 'application/vnd.github+json',
          'User-Agent': 'Sena-Repo-Updater',
          'Cache-Control': 'no-cache',
        });
      final response = await http
          .sendLogged(client, request, label: '客户端版本查询')
          .timeout(const Duration(seconds: 12));
      if (response.statusCode == 403 || response.statusCode == 429) {
        throw const UpdateFailure('GitHub 暂时限制了请求，请稍后再试');
      }
      if (response.statusCode != 200) {
        throw UpdateFailure('无法读取官方发布信息（HTTP ${response.statusCode}）');
      }
      final body = await response.stream.bytesToString().timeout(const Duration(seconds: 15));
      return jsonDecode(body);
    } on TimeoutException {
      throw const UpdateFailure('连接 GitHub 超时，请检查网络后重试');
    } on IOException {
      throw const UpdateFailure('无法连接 GitHub，请检查网络后重试');
    } on http.ClientException {
      throw const UpdateFailure('无法连接 GitHub，请检查网络后重试');
    } finally {
      client.close();
    }
  }

  Future<Map> _release(String channel) async {
    if (channel == 'dev') return await _get('releases/tags/dev-release') as Map;
    for (var page = 1; page <= 10; page++) {
      final releases = await _get('releases?per_page=100&page=$page') as List;
      final matches = releases.whereType<Map>().where((r) {
        final tag = '${r['tag_name']}';
        return r['draft'] == false &&
            r['published_at'] != null &&
            _tag.hasMatch(tag) &&
            clientChannel(tag) == channel;
      }).toList()..sort((a, b) => '${b['published_at']}'.compareTo('${a['published_at']}'));
      if (matches.isNotEmpty) return matches.first;
      if (releases.length < 100) break;
    }
    throw UpdateFailure('${clientChannels[channel]}通道暂无已发布版本，可切换通道或等待后续发布');
  }

  Future<ClientRelease> check(ClientBuild build, String channel) async {
    if (!clientChannels.containsKey(channel)) throw const UpdateFailure('未知的客户端更新通道');
    final release = await _release(channel);
    final tag = release['tag_name'] as String;
    if (release['draft'] != false ||
        release['published_at'] == null ||
        channel == 'dev' && tag != 'dev-release') {
      throw const UpdateFailure('目标版本尚未发布');
    }
    final body = '${release['body'] ?? ''}';
    final sha = RegExp(
      r'^(?:- )?(?:构建)?提交: \[`?([a-f0-9]{7})`?\]\(https://github\.com/'
      '$clientRepository/commit/([a-f0-9]{40})\\)',
      multiLine: true,
    ).allMatches(body).where((m) => m[2]!.startsWith(m[1]!)).lastOrNull?.group(2);
    if (sha == null) throw const UpdateFailure('官方发布记录缺少构建提交，无法确认版本');
    final version = channel == 'dev' ? 'dev-${sha.substring(0, 7)}' : tag;
    if (channel == 'dev' && !'${release['name']}'.endsWith(version)) {
      throw const UpdateFailure('开发版正在发布，请稍后再检查');
    }
    final name = build.package.filename(version, build.arch);
    final assets = (release['assets'] as List).whereType<Map>().where(
      (a) => a['name'] == name && a['state'] == 'uploaded',
    );
    if (assets.length != 1) throw UpdateFailure('该通道未提供 ${build.label} 安装包');
    final asset = assets.single;
    final digest = RegExp(r'^sha256:([a-f0-9]{64})$').firstMatch('${asset['digest']}')?.group(1);
    final size = asset['size'];
    if (digest == null || size is! int || size <= 0 || size > 2 * 1024 * 1024 * 1024) {
      throw const UpdateFailure('安装包缺少有效的官方 SHA-256 或大小信息');
    }
    final code = int.tryParse(
      RegExp(r'<!-- android-version-code: (\d+) -->').firstMatch(body)?.group(1) ?? '',
    );
    final current = build.commit == sha;
    String? blocked;
    if (!_sha.hasMatch(build.commit)) {
      blocked = '当前客户端缺少官方构建编号，无法安全判断更新顺序';
    } else if (!current &&
        build.package == ClientPackage.apk &&
        (code == null || build.androidCode == null || code <= build.androidCode!)) {
      blocked = '所选通道的 Android 版本不高于当前安装版本，已保留通道设置，等待后续发布。';
    } else if (!current) {
      final ref = await _get('git/ref/tags/$tag') as Map;
      var object = ref['object'] as Map;
      if (object['type'] == 'tag' && _sha.hasMatch('${object['sha']}')) {
        object = (await _get('git/tags/${object['sha']}'))['object'] as Map;
      }
      if (object['type'] != 'commit' || object['sha'] != sha) {
        throw const UpdateFailure('发布标签与安装包构建提交不一致，请稍后重新检查');
      }
      final comparison = await _get('compare/${build.commit}...$sha?per_page=1') as Map;
      if (comparison['status'] != 'ahead') {
        blocked = '目标提交早于当前版本或不在同一升级路径，已保留通道设置，等待后续发布。';
      }
    }
    final notes = body
        .split(RegExp(r'^## 下载', multiLine: true))
        .first
        .split(RegExp(r'^## (?:最近更新|本次更新|更新内容).*$', multiLine: true))
        .last
        .replaceAllMapped(RegExp(r'\[([^\]]+)\]\([^)]+\)'), (m) => m[1]!)
        .replaceAll(RegExp(r'<!--[^>]*-->|^#+\s+|\*\*|`', multiLine: true), '')
        .trim();
    return ClientRelease(
      channel: channel,
      version: version,
      commit: sha,
      filename: name,
      size: size,
      digest: digest,
      published: DateTime.parse(release['published_at']),
      notes: notes,
      current: current,
      blocked: blocked,
      androidCode: code,
    );
  }
}
