/// Sena Repo Client — GalGame Private Library Manager
///
/// Cross-platform client for Windows, Android, and Linux.
library;

import "dart:async";
import "dart:io"
    show
        HttpOverrides,
        InternetAddress,
        Platform,
        ServerSocket,
        Socket,
        exit;
import "dart:ui" show PlatformDispatcher, PointerDeviceKind;

import "package:flutter/material.dart";
import "package:flutter/services.dart";
import "package:provider/provider.dart";
import "package:shared_preferences/shared_preferences.dart";
import "package:window_manager/window_manager.dart";

import "providers/settings_provider.dart";
import "providers/game_provider.dart";
import "providers/theme_provider.dart";
import "screens/connect_screen.dart";
import "services/tray_service.dart";
import "services/logger_service.dart";
import "services/notification_service.dart";
import "services/download_service.dart";
import 'services/client_update_service.dart';
import 'screens/update_center_screen.dart';
import "services/secure_store.dart";
import "widgets/feedback_dialog.dart";
import "widgets/app_dialog.dart";
import "widgets/app_motion.dart";
import 'widgets/app_shell.dart' show AppBackdrop;
import "services/tls_policy.dart";
import "utils/theme_utils.dart";

/// Palette derived from the accent, but with neutral surfaces and outlines.
///
/// `ColorScheme.fromSeed` tints every surface with the seed, which made cards,
/// borders and menus pick up the accent colour. Only interactive elements
/// keep the accent here.
ColorScheme _neutralSurfaceScheme(Color accent) {
  final base = ColorScheme.fromSeed(
    seedColor: accent,
    brightness: Brightness.light,
  );
  return base.copyWith(
    surface: const Color(0xFFFFFFFF),
    surfaceTint: const Color(0xFFFFFFFF),
    surfaceContainerLowest: const Color(0xFFFFFFFF),
    surfaceContainerLow: const Color(0xFFF8FAFC),
    surfaceContainer: const Color(0xFFF4F7FB),
    surfaceContainerHigh: const Color(0xFFF1F4F9),
    surfaceContainerHighest: const Color(0xFFEEF1F7),
    outline: const Color(0xFFCBD3DF),
    outlineVariant: const Color(0xFFE3E7EE),
  );
}

final trayService = TrayService();

ServerSocket? _lockServer;
const _instancePort = 11452;

/// Acquire single-instance lock. If already running, signal the existing
/// instance to show itself and return false.
Future<bool> _acquireSingleInstanceLock() async {
  try {
    _lockServer =
        await ServerSocket.bind(InternetAddress.loopbackIPv4, _instancePort);
    return true;
  } catch (_) {
    // Another instance is already running — tell it to come to front
    try {
      final s = await Socket.connect(
        InternetAddress.loopbackIPv4,
        _instancePort,
        timeout: const Duration(milliseconds: 500),
      );
      await s.close();
    } catch (_) {}
    return false;
  }
}

/// Start listening for "show" signals from subsequent launches.
/// Must be called AFTER windowManager.ensureInitialized().
void _startInstanceListener() {
  _lockServer?.listen((Socket s) {
    s.destroy();
    windowManager.show();
    windowManager.focus();
  });
}

void main() {
  runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();
    FlutterError.onError = (details) {
      FlutterError.presentError(details);
      LoggerService().error(
        "Flutter framework error",
        details.exception,
        details.stack,
      );
    };
    PlatformDispatcher.instance.onError = (error, stackTrace) {
      LoggerService().error("Uncaught platform error", error, stackTrace);
      return true;
    };

    HttpOverrides.global = StrictCertificatePolicy();
    // Prevent Android system bars from overlapping the app
    if (Platform.isAndroid) {
      SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        systemNavigationBarIconBrightness: Brightness.light,
      ));
    }
    NotificationService().init();
    unawaited(DownloadService().ready);
    LoggerService().cleanOldLogs();
    LoggerService().info("client startup: platform=${Platform.operatingSystem}");
    if (Platform.isMacOS) {
      unawaited(WidgetsBinding.instance.waitUntilFirstFrameRasterized.then((_) {
        LoggerService().info('macOS first frame rendered');
      }));
    }

    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      if (!await _acquireSingleInstanceLock()) {
        LoggerService().warn("client startup blocked: another instance is active");
        await LoggerService().flush();
        exit(0);
      }
      await windowManager.ensureInitialized();
      windowManager.setTitle(Platform.isMacOS ? 'Sena Repo' : 'Sena-Repo,bye~bye~');
      _startInstanceListener();
    }

    // Disclaimer / EULA check
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool("disclaimer_agreed") != true) {
      final agreed = await _showDisclaimer();
      if (agreed != true) {
        LoggerService().warn("client startup cancelled: disclaimer rejected");
        await LoggerService().flush();
        exit(0);
      }
      await prefs.setBool("disclaimer_agreed", true);
    }

    runApp(const SenaRepoApp());
  }, (error, stackTrace) {
    LoggerService().error("Uncaught zone error", error, stackTrace);
  });
}

Future<bool?> _showDisclaimer() async {
  final result = Completer<bool?>();
  runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(fontFamilyFallback: appFontFamilyFallback),
    home: Builder(
      builder: (context) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          showAppDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (ctx) => AlertDialog(
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20)),
              title: Column(children: [
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: Image.asset(
                    "assets/icon.png",
                    width: 72,
                    height: 72,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(18),
                        gradient: const LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [Color(0xFF7C3AED), Color(0xFFA855F7)],
                        ),
                      ),
                      child: const Icon(Icons.videogame_asset,
                          size: 36, color: Colors.white),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                const Text("欢迎使用 Sena Repo",
                    style:
                        TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                const SizedBox(height: 6),
                const Text("免责声明",
                    style: TextStyle(fontSize: 13, color: Colors.grey)),
              ]),
              content: const SizedBox(
                width: 420,
                child: SingleChildScrollView(
                  child: Column(children: [
                    Divider(height: 1),
                    SizedBox(height: 12),
                    _DisclaimerItem(
                        icon: Icons.folder_special,
                        text: "本项目为开源项目，仅用于合法用途，管理您有权使用的游戏与应用。"),
                    _DisclaimerItem(
                        icon: Icons.shield, text: "您需要自行确认资源与第三方组件的合法性。"),
                    _DisclaimerItem(
                        icon: Icons.block,
                        text: "本项目不提供游戏本体、破解资源、绕过授权的能力或任何违规用途的支持。"),
                    _DisclaimerItem(
                        icon: Icons.warning_amber,
                        text: "本项目由 AI 辅助开发，安全性未经审计，服务端部署至公网前请自行加固。"),
                  ]),
                ),
              ),
              actions: const [
                _DisclaimerActions(),
              ],
            ),
          ).then((value) {
            result.complete(value);
          });
        });
        return const Scaffold(body: SizedBox.shrink());
      },
    ),
  ));
  return result.future;
}

class _DisclaimerItem extends StatelessWidget {
  final IconData icon;
  final String text;
  const _DisclaimerItem({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon,
            size: 18, color: const Color(0xFF7C3AED).withValues(alpha: 0.7)),
        const SizedBox(width: 12),
        Expanded(
            child:
                Text(text, style: const TextStyle(fontSize: 14, height: 1.5))),
      ]),
    );
  }
}

class _DisclaimerActions extends StatelessWidget {
  const _DisclaimerActions();

  @override
  Widget build(BuildContext context) {
    return Row(mainAxisAlignment: MainAxisAlignment.end, children: [
      TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text("不同意")),
      const SizedBox(width: 8),
      FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text("同意")),
    ]);
  }
}

class SenaRepoApp extends StatefulWidget {
  const SenaRepoApp({super.key});

  @override
  State<SenaRepoApp> createState() => _SenaRepoAppState();
}

class _DesktopTouchScrollBehavior extends MaterialScrollBehavior {
  const _DesktopTouchScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
        PointerDeviceKind.touch,
        PointerDeviceKind.stylus,
        PointerDeviceKind.invertedStylus,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.mouse,
      };
}

class _SenaRepoAppState extends State<SenaRepoApp> with WindowListener {
  final _navigator = GlobalKey<NavigatorState>();
  bool _storageWarningShown = false;

  void _storageChanged() {
    if (_storageWarningShown || !SecureStore.unavailable.value) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = _navigator.currentState?.overlay?.context;
      if (!mounted || context == null || _storageWarningShown) return;
      _storageWarningShown = true;
      showFeedbackDialog(context, '系统安全存储不可用，无法保证保存登录状态。重启后可能需要重新登录。', title: '凭据存储不可用');
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  Future<bool> _confirmDownloadRestart(DownloadTask task, String reason) async {
    final context = _navigator.currentState?.overlay?.context;
    if (!mounted || context == null) return false;
    String size(int bytes) => '${(bytes / 1048576).toStringAsFixed(1)} MB';
    return await showAppDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('无法继续原下载任务'),
        content: Text('${task.fileName}\n\n$reason。\n'
            '已记录进度：${size(task.receivedBytes)}${task.totalBytes > 0 ? ' / ${size(task.totalBytes)}' : ''}\n\n'
            '重新下载会清除当前任务的临时数据。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('重新下载')),
          FilledButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('保留断点')),
        ],
      ),
    ) ?? false;
  }

  @override
  void initState() {
    super.initState();
    SecureStore.unavailable.addListener(_storageChanged);
    DownloadService().confirmRestart = _confirmDownloadRestart;
    _storageChanged();
    unawaited(SecureStore.migrateLegacy());
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      windowManager.addListener(this);
      _initTray();
    }
  }

  Future<void> _initTray() async {
    // Delay to ensure window is fully created before setting preventClose
    await Future.delayed(const Duration(milliseconds: 500));
    await windowManager.setPreventClose(true);
    try {
      await trayService.init(onQuit: () {
        exit(0);
      });
    } catch (error) {
      LoggerService().warn('托盘初始化失败 reason=${error.runtimeType}');
      if (Platform.isMacOS) await windowManager.setPreventClose(false);
    }
    final prefs = await SharedPreferences.getInstance();
    final enabled = prefs.getBool("minimize_to_tray") ?? false;
    await trayService.setEnabled(enabled);
  }

  @override
  void onWindowClose() async {
    final prefs = await SharedPreferences.getInstance();
    final enabled = prefs.getBool("minimize_to_tray") ?? false;
    if (enabled) {
      await windowManager.hide();
    } else {
      exit(0);
    }
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => ClientUpdateService()
          ..onNotice = (kind, message) async {
            final context = _navigator.currentState?.overlay?.context;
            if (mounted && context != null) await showClientUpdateNotice(context, kind, message);
          }),
        ChangeNotifierProvider(
            create: (_) => SettingsProvider()..loadSettings()),
        ChangeNotifierProvider(create: (_) => GameProvider()),
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
      ],
      child: Consumer<ThemeProvider>(
        builder: (context, theme, _) => MaterialApp(
          navigatorKey: _navigator,
          title: "Sena Repo",
          debugShowCheckedModeBanner: false,
          scrollBehavior: const _DesktopTouchScrollBehavior(),
          builder: (context, navigator) => AppBackdrop(child: navigator!),
          theme: ThemeData(
            pageTransitionsTheme: AppMotion.routes,
            colorScheme: _neutralSurfaceScheme(theme.accentColor),
            useMaterial3: true,
            visualDensity: VisualDensity.standard,
            scaffoldBackgroundColor: const Color(0xFFECEFF5),
            dialogTheme: DialogThemeData(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.transparent,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18),
                  side: const BorderSide(color: Color(0xFFE3E7EE))),
              titleTextStyle: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600,
                  color: Color(0xFF111827), fontFamilyFallback: appFontFamilyFallback),
            ),
            fontFamilyFallback: appFontFamilyFallback,
            appBarTheme: const AppBarTheme(
              centerTitle: false,
              elevation: 0,
              scrolledUnderElevation: 0,
              backgroundColor: Color(0x00F4F6F8),
              foregroundColor: Color(0xFF111827),
              titleTextStyle: TextStyle(
                color: Color(0xFF111827),
                fontSize: 18,
                fontWeight: FontWeight.w700,
                fontFamilyFallback: appFontFamilyFallback,
              ),
            ),
            cardTheme: CardThemeData(
              elevation: 0,
              color: Colors.white,
              margin: EdgeInsets.zero,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            inputDecorationTheme: InputDecorationTheme(
              filled: true,
              fillColor: Colors.white,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: Color(0xFFD8DEE8)),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: Color(0xFF3B82F6)),
              ),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            ),
            filledButtonTheme: FilledButtonThemeData(
              style: FilledButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
            outlinedButtonTheme: OutlinedButtonThemeData(
              style: OutlinedButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
            iconButtonTheme: IconButtonThemeData(
              style: IconButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
            ),
            navigationBarTheme: NavigationBarThemeData(
              height: 68,
              indicatorShape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
              ),
              labelTextStyle: WidgetStateProperty.all(
                const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  fontFamilyFallback: appFontFamilyFallback,
                ),
              ),
            ),
            chipTheme: ChipThemeData(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
          home: const ConnectScreen(),
        ),
      ),
    );
  }

  @override
  void dispose() {
    DownloadService().confirmRestart = null;
    SecureStore.unavailable.removeListener(_storageChanged);
    windowManager.removeListener(this);
    super.dispose();
  }
}
