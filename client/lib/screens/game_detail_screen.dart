/// Game detail screen — Playnite-style layout with cover on right, metadata grid on left.
library;

import "dart:async";
import "dart:convert";
import "dart:io" show Platform;
import "dart:ui" show ImageFilter;

import "package:flutter/material.dart";
import '../widgets/app_dialog.dart';
import '../widgets/feedback_dialog.dart';
import "package:provider/provider.dart";
import "package:file_picker/file_picker.dart";
import "../services/logged_http.dart" as http;
import "package:shared_preferences/shared_preferences.dart";

import "../models/game.dart";
import "../services/api_client.dart";
import "../services/download_service.dart";
import '../services/download_layout.dart';
import "../services/file_open_service.dart";
import "../services/logger_service.dart";
import "../services/manager_install_service.dart";
import '../widgets/game_apk_install_button.dart';
import '../widgets/installed_game_actions.dart';
import "../providers/game_provider.dart";
import "../utils/local_dirs.dart";
import "../utils/theme_utils.dart";
import "../widgets/app_shell.dart";
import '../widgets/app_motion.dart' show MacDetailRoute;
import "../widgets/game_description.dart";
import '../widgets/library_cover.dart';
import "../widgets/nsfw_image.dart";
import "game_edit_screen.dart";

part 'game_detail/desktop.dart';
part 'game_detail/mobile.dart';
part 'game_detail/install_options.dart';
part 'game_detail/progress_dialog.dart';

Future<void> _showDialog(BuildContext ctx, String title, String msg) =>
    showFeedbackDialog(ctx, msg, title: title, error: title.endsWith('失败') || title == '错误',
        icon: title == '完成' ? Icons.check_circle_outline : null);

class GameDetailScreen extends StatefulWidget {
  final int gameId;
  final GameSummary? summary;
  final Future<GameDetail?>? _initial;

  const GameDetailScreen({super.key, required this.gameId})
      : summary = null, _initial = null;

  GameDetailScreen._fromLibrary(GameSummary game, ApiClient api)
      : gameId = game.id, summary = game, _initial = _fetch(api, game.id);

  static Future<void> open(BuildContext context, GameSummary game) {
    final screen = GameDetailScreen._fromLibrary(
      game,
      context.read<GameProvider>().api,
    );
    return Navigator.push<void>(
      context,
      Theme.of(context).platform == TargetPlatform.macOS
          ? MacDetailRoute(
              builder: (_) => screen,
              reduced: MediaQuery.disableAnimationsOf(context),
            )
          : MaterialPageRoute<void>(builder: (_) => screen),
    );
  }

  static Future<GameDetail?> _fetch(ApiClient api, int id) async {
    final scope = api.sessionScope;
    try {
      final result = await api.getGame(id);
      return scope == api.sessionScope ? result : null;
    } catch (error) {
      LoggerService().warn('读取游戏详情失败: game=$id reason=${error.runtimeType}');
      return null;
    }
  }

  @override
  State<GameDetailScreen> createState() => _GameDetailScreenState();
}

class _GameDetailScreenState extends State<GameDetailScreen>
    with WidgetsBindingObserver {
  GameDetail? _game;
  int _refreshKey = 0;
  bool _isLoading = true;
  final Set<String> _revealedSpoilerTags = <String>{};

  // Pending download info — retried after storage permission granted
  GameDetail? _pendingGame;
  GameVersion? _pendingVersion;
  String? _pendingTargetDir;
  String? _pendingRelative;

  ApiClient get _api => context.read<GameProvider>().api;
  String get _baseUrl => _api.baseUrl;

  Future<bool> _refreshIsAdmin() async {
    final requestOrigin = _baseUrl;
    final generation = ApiClient.sessionGeneration;
    final prefs = await SharedPreferences.getInstance();
    var isAdmin = prefs.getBool("is_admin") ?? false;
    try {
      final resp = await http
          .get(
            Uri.parse("$_baseUrl/api/auth/profile/me"),
            headers: _api.headers,
          )
          .timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        isAdmin = data["is_admin"] == true;
        await ApiClient.persistSessionInfo(
          serverBaseUrl: requestOrigin, expectedGeneration: generation,
          userId: data["id"] is int
              ? data["id"] as int
              : int.tryParse(data["id"]?.toString() ?? "") ?? 0,
          username: data["username"]?.toString(),
          isAdmin: isAdmin,
          role: data["role"]?.toString(),
        );
      }
    } catch (_) {}
    return isAdmin;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load(widget._initial));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _pendingGame != null &&
        _pendingVersion != null) {
      _retryPendingDownload();
    }
  }

  Future<void> _retryPendingDownload() async {
    final game = _pendingGame;
    final v = _pendingVersion;
    final targetDir = _pendingTargetDir;
    final relative = _pendingRelative;
    _pendingGame = null;
    _pendingVersion = null;
    _pendingTargetDir = null;
    _pendingRelative = null;
    if (game == null || v == null || !mounted) return;
    final granted = await DownloadService().checkStoragePermissionGranted();
    if (granted) {
      _startDownload(game, v, targetDir: targetDir, relative: relative);
    }
  }

  Future<void> _load([Future<GameDetail?>? initial]) async {
    if (!mounted) return;
    if (!_isLoading) setState(() => _isLoading = true);
    final game = await (initial ?? GameDetailScreen._fetch(_api, widget.gameId));
    if (!mounted) return;
    setState(() {
      _game = game;
      _isLoading = false;
      _refreshKey++;
      _revealedSpoilerTags.clear();
    });
  }

  ImageFrameBuilder? _artworkFrame({bool waitingForBanner = false}) {
    final route = ModalRoute.of(context);
    if (route is! MacDetailRoute) return null;
    // Narrow windows cannot place the cover until we know if a banner exists.
    if (waitingForBanner) {
      return (_, child, _, _) => Opacity(opacity: 0, child: child);
    }
    return route.artworkFrame;
  }

  Widget _cover(GameDetail? game, {bool desktop = false}) {
    final summary = widget.summary;
    if (summary != null &&
        _refreshKey <= 1 &&
        (game == null ||
            (summary.id == game.id &&
                summary.coverPath == game.coverPath &&
                summary.isNsfw == game.isNsfw))) {
      return LibraryCover(
        game: summary,
        baseUrl: _baseUrl,
        frameBuilder: _artworkFrame(waitingForBanner: !desktop && game == null),
        placeholder: (_) => _coverPlaceholder(),
      );
    }
    if (game == null || game.coverPath?.isNotEmpty != true) {
      return _coverPlaceholder();
    }
    final name = game.coverPath!.split(RegExp(r'[/\\]')).last;
    final url = Uri.parse(_baseUrl).replace(
      pathSegments: ['api', 'files', 'covers', name],
      queryParameters: {'t': '${game.updatedAt}-$_refreshKey'},
    ).toString();
    return NsfwImage(
      isNsfw: game.isNsfw,
      child: Image.network(
        url,
        headers: mediaHeadersFor(url),
        fit: BoxFit.cover,
        frameBuilder: _artworkFrame(),
        errorBuilder: (_, __, ___) => _coverPlaceholder(),
      ),
    );
  }

  Widget _mobileHero(GameDetail? game, bool wide) {
    final path = game?.bgPath;
    final banner = game != null && (path == null || path.isEmpty)
        ? const SizedBox(width: double.infinity)
        : Padding(
            padding: EdgeInsets.fromLTRB(wide ? 16 : 0, wide ? 12 : 0, wide ? 16 : 0, 0),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(wide ? 14 : 0),
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: ColoredBox(
                  color: cardBg(context),
                  child: game == null ? null : _background(game),
                ),
              ),
            ),
          );
    if (ModalRoute.of(context) is MacDetailRoute) return banner;
    return AnimatedSize(
      alignment: Alignment.topCenter,
      curve: AppMotion.curve,
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AppMotion.fast,
      child: banner,
    );
  }

  Widget _background(GameDetail game, {bool desktop = false}) {
    final name = game.bgPath!.split(RegExp(r'[/\\]')).last;
    final url = Uri.parse(_baseUrl).replace(
      pathSegments: ['api', 'files', 'backgrounds', name],
      queryParameters: {'t': '${game.updatedAt}-$_refreshKey'},
    ).toString();
    return NsfwImage(
      isNsfw: game.isNsfw,
      child: Image.network(
        url,
        key: ValueKey((game.id, name, game.isNsfw)),
        headers: mediaHeadersFor(url),
        width: double.infinity,
        fit: BoxFit.cover,
        frameBuilder: _artworkFrame(),
        gaplessPlayback: true,
        errorBuilder: (_, __, ___) => desktop ? _desktopMediaPlaceholder() : const SizedBox.shrink(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final game = _game;
    final summary = widget.summary;
    final name = game?.name ?? summary?.name ?? '游戏详情';

    return AppScaffold(
      title: name,
      subtitle: "游戏详情、资源和下载操作",
      leading: const Icon(Icons.videogame_asset_outlined, size: 24),
      scrollable: false,
      padding: EdgeInsets.zero,
      maxWidth: 1480,
      actions: [
        AppActionButton(
          icon: Icons.edit_outlined,
          label: "编辑",
          onPressed: game == null || _isLoading ? null : () async {
            final isAdmin = await _refreshIsAdmin();
            if (!context.mounted) return;
            if (!isAdmin) {
              await showPermissionFeedback(context, '编辑游戏');
              return;
            }
            final changed = await Navigator.push<bool>(
              context,
              MaterialPageRoute(builder: (_) => GameEditScreen(game: game)),
            );
            if (changed == true && context.mounted) {
              unawaited(context.read<GameProvider>().refreshGames());
              _load();
            }
          },
        ),
      ],
      child: _body(game, name),
    );
  }

  Widget _section(String t, [IconData? icon]) => Padding(
        padding: const EdgeInsets.only(bottom: 8, top: 4),
        child: Row(
          children: [
            if (icon != null) ...[
              Icon(icon, size: 18, color: sectionIconColor(context)),
              const SizedBox(width: 6),
            ],
            Text(
              t,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: sectionTextColor(context),
              ),
            ),
          ],
        ),
      );

  Widget _fieldCard({required List<Widget> children}) => AppSurface(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        radius: AppRadius.md,
        child: Column(children: children),
      );

  Widget _tagCard(
    List<Tag> tags, {
    bool centered = false,
    bool compact = false,
  }) =>
      AppSurface(
        padding: const EdgeInsets.all(14),
        radius: AppRadius.md,
        child: _tagChips(tags, centered: centered, compact: compact),
      );

  Widget _hintCard(String text) => AppSurface(
        padding: const EdgeInsets.all(16),
        radius: AppRadius.md,
        child: Row(
          children: [
            Icon(Icons.info_outline, size: 18, color: hintColor(context)),
            const SizedBox(width: 8),
            Text(
              text,
              style: AppText.bodyMedium.copyWith(color: hintColor(context)),
            ),
          ],
        ),
      );

  Widget _mobileMetadataCard(GameDetail game) => _fieldCard(
        children: [
          _metadataInfoRow("VNDB", game.vndbId),
          _divider(),
          _metadataInfoRow("Steam", game.steamId),
          _divider(),
          _metadataInfoRow("Bangumi", game.bangumiId),
          _divider(),
          _metadataInfoRow("Hikarinagi", game.hikarinagiId),
          _divider(),
          _metadataInfoRow("NextMoe", game.nextmoeId),
        ],
      );

  Color _platformColor(String platform) {
    switch (platform.toLowerCase()) {
      case "pc":
        return Colors.blue;
      case "安卓直装":
        return Colors.green;
      case "手机模拟器":
        return Colors.purple;
      case "ios":
        return Colors.teal;
      case "未分类":
        return Colors.blueGrey;
    }
    const palette = [
      Colors.indigo,
      Colors.pink,
      Colors.brown,
      Colors.cyan,
      Colors.deepOrange,
      Colors.lightBlue,
    ];
    final seed = platform.codeUnits.fold<int>(0, (sum, unit) => sum + unit);
    return palette[seed % palette.length];
  }

  Widget _infoRow(String label, String? value, [IconData? icon]) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 18, color: hintColor(context)),
            const SizedBox(width: 8),
          ],
          SizedBox(
            width: 70,
            child: Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Text(
                label,
                style: AppText.bodyMedium.copyWith(color: hintColor(context)),
              ),
            ),
          ),
          Expanded(
            child: Text(
              value?.isNotEmpty == true ? value! : "—",
              style: AppText.body.copyWith(
                color: value?.isNotEmpty == true ? null : Colors.grey[700],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _metadataInfoRow(String label, String? value) {
    final active = value?.trim().isNotEmpty == true;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          Icon(Icons.tag_outlined, size: 18, color: hintColor(context)),
          const SizedBox(width: 8),
          SizedBox(
            width: 84,
            child: Text(
              label,
              style: AppText.bodyMedium.copyWith(color: hintColor(context)),
            ),
          ),
          Expanded(
            child: Text(
              active ? value!.trim() : "未关联",
              textAlign: TextAlign.right,
              overflow: TextOverflow.ellipsis,
              style: AppText.body.copyWith(
                color: active
                    ? Theme.of(context).colorScheme.primary
                    : hintColor(context),
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _divider() =>
      Divider(height: 1, thickness: 0.5, color: cardBorder(context));

  Widget _tagChips(
    List<Tag> tags, {
    bool centered = false,
    bool compact = false,
  }) {
    return Wrap(
      alignment: centered ? WrapAlignment.center : WrapAlignment.start,
      spacing: compact ? 6 : 8,
      runSpacing: compact ? 6 : 8,
      children: tags.map((tag) {
        final color = tag.isSpoiler ? Colors.red.shade700 : _tagColor(tag);
        final revealKey = _tagRevealKey(tag);
        final isHiddenSpoiler =
            tag.isSpoiler && !_revealedSpoilerTags.contains(revealKey);
        final label = Text(
          tag.name,
          style: AppText.caption.copyWith(
            color: color,
            fontWeight: FontWeight.w700,
          ),
        );
        final child = isHiddenSpoiler
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ClipRect(
                    child: ImageFiltered(
                      imageFilter: ImageFilter.blur(sigmaX: 4, sigmaY: 4),
                      child: label,
                    ),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    "揭示",
                    style: AppText.caption.copyWith(
                      color: color.withValues(alpha: 0.78),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              )
            : label;

        return Tooltip(
          message: tag.isSpoiler
              ? (isHiddenSpoiler ? "点击揭示剧透标签" : "点击隐藏剧透标签")
              : tag.name,
          child: Semantics(
            button: tag.isSpoiler,
            label: tag.isSpoiler
                ? (isHiddenSpoiler ? "剧透标签，点击揭示" : "${tag.name}，剧透标签")
                : tag.name,
            child: InkWell(
              borderRadius: BorderRadius.circular(999),
              onTap: tag.isSpoiler
                  ? () {
                      setState(() {
                        if (isHiddenSpoiler) {
                          _revealedSpoilerTags.add(revealKey);
                        } else {
                          _revealedSpoilerTags.remove(revealKey);
                        }
                      });
                    }
                  : null,
              child: Container(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 9 : 11,
                  vertical: compact ? 5 : 6,
                ),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: tag.isSpoiler ? 0.08 : 0.10),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: color.withValues(alpha: tag.isSpoiler ? 0.28 : 0.24),
                  ),
                ),
                child: child,
              ),
            ),
          ),
        );
      }).toList(),
    );
  }

  String _tagRevealKey(Tag tag) =>
      tag.id > 0 ? "id:${tag.id}" : "name:${tag.name}";

  Color _tagColor(Tag tag) {
    final raw = tag.color.trim();
    final hex = raw.startsWith("#") ? raw.substring(1) : raw;
    if (hex.length == 6 || hex.length == 8) {
      final value = int.tryParse(hex, radix: 16);
      if (value != null) {
        return Color(hex.length == 6 ? 0xFF000000 | value : value);
      }
    }
    return Theme.of(context).colorScheme.primary;
  }

  Widget _coverPlaceholder() => Container(
        decoration: BoxDecoration(
          color: Theme.of(context).brightness == Brightness.dark
              ? Colors.grey[850]
              : Colors.grey[200],
          borderRadius: BorderRadius.circular(12),
        ),
        width: 200,
        height: 280,
        child: Center(
          child: Icon(
            Icons.image,
            size: 64,
            color: Theme.of(context).brightness == Brightness.dark
                ? Colors.grey[700]
                : Colors.grey[400],
          ),
        ),
      );

  int _metadataCompleteness(GameDetail game) {
    final checks = <bool>[
      game.coverPath?.isNotEmpty == true,
      game.bgPath?.isNotEmpty == true,
      game.description?.isNotEmpty == true,
      game.developer?.isNotEmpty == true,
      game.releaseDate?.isNotEmpty == true,
      game.lengthMinutes > 0 || game.length > 0,
      game.tags.isNotEmpty,
      game.versions.isNotEmpty,
      game.vndbId?.isNotEmpty == true ||
          game.steamId?.isNotEmpty == true ||
          game.bangumiId?.isNotEmpty == true ||
          game.hikarinagiId?.isNotEmpty == true,
    ];
    final filled = checks.where((value) => value).length;
    return ((filled / checks.length) * 100).round();
  }

  List<String> _metadataMissingLabels(GameDetail game) {
    final missing = <String>[];
    if (game.coverPath?.isNotEmpty != true) missing.add("封面");
    if (game.bgPath?.isNotEmpty != true) missing.add("背景");
    if (game.description?.isNotEmpty != true) missing.add("简介");
    if (game.developer?.isNotEmpty != true) missing.add("开发商");
    if (game.releaseDate?.isNotEmpty != true) missing.add("发售日");
    if (game.lengthMinutes <= 0 && game.length <= 0) missing.add("平均时长");
    if (game.tags.isEmpty) missing.add("标签");
    if (game.versions.isEmpty) missing.add("版本");
    if (game.vndbId?.isNotEmpty != true &&
        game.steamId?.isNotEmpty != true &&
        game.bangumiId?.isNotEmpty != true &&
        game.hikarinagiId?.isNotEmpty != true) {
      missing.add("来源ID");
    }
    return missing;
  }

  int _totalVersionBytes(GameDetail game) =>
      game.versions.fold(0, (total, version) => total + version.fileSize);

  int _versionSourceCount(GameDetail game) => game.versions
      .map((version) => _versionSourceLabel(version))
      .where((source) => source.isNotEmpty)
      .toSet()
      .length;

  String _versionSourceLabel(GameVersion version) {
    final type = version.sourceType.trim().toLowerCase();
    return switch (type) {
      "openlist" => "OpenList",
      "local" => "本地",
      "steam_patch" => "Steam 补丁库",
      "" => "本地",
      _ => version.sourceType,
    };
  }

  String _versionSourceDetail(GameVersion version) {
    final label = _versionSourceLabel(version);
    final path = version.sourcePath?.trim();
    if (path != null && path.isNotEmpty) return "$label · $path";
    return label;
  }

  String _formatPlaytime(GameDetail game) {
    final minutes = game.lengthMinutes;
    if (minutes > 0) {
      final h = minutes ~/ 60;
      final m = minutes % 60;
      if (h > 0 && m > 0) return "$h 小时 $m 分";
      if (h > 0) return "$h 小时";
      return "$m 分";
    }
    // Fallback: VNDB length category
    switch (game.length) {
      case 1:
        return "很短 (< 2h)";
      case 2:
        return "短 (2–10h)";
      case 3:
        return "中等 (10–30h)";
      case 4:
        return "长 (30–50h)";
      case 5:
        return "很长 (> 50h)";
      default:
        return "—";
    }
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return "$bytes B";
    if (bytes < 1048576) return "${(bytes / 1024).toStringAsFixed(1)} KB";
    if (bytes < 1073741824) return "${(bytes / 1048576).toStringAsFixed(1)} MB";
    return "${(bytes / 1073741824).toStringAsFixed(1)} GB";
  }

}
