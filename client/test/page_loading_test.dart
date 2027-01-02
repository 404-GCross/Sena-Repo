import 'dart:async';
import 'dart:convert';
import 'dart:ui' show PictureRecorder, PointerDeviceKind;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:sena_repo/models/game.dart';
import 'package:sena_repo/providers/game_provider.dart';
import 'package:sena_repo/providers/settings_provider.dart';
import 'package:sena_repo/providers/theme_provider.dart';
import 'package:sena_repo/screens/agent_screen.dart';
import 'package:sena_repo/screens/backup_screen.dart';
import 'package:sena_repo/screens/game_detail_screen.dart';
import 'package:sena_repo/screens/game_edit_screen.dart';
import 'package:sena_repo/screens/home_screen.dart';
import 'package:sena_repo/screens/platform_categories_screen.dart';
import 'package:sena_repo/screens/profile_screen.dart';
import 'package:sena_repo/screens/settings_screen.dart';
import 'package:sena_repo/services/client_update_service.dart';
import 'package:sena_repo/widgets/app_shell.dart';
import 'package:sena_repo/widgets/game_description.dart';

const _game = {'id': 42, 'name': 'Summer', 'company_name': 'Studio'};

http.Response _reply(Object json) => http.Response(
  jsonEncode(json),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Future<void> _mount(
  WidgetTester tester, {
  bool jobs = false,
  bool narrow = false,
  TargetPlatform? platform,
  Map<String, dynamic> summary = _game,
  GlobalKey? frame,
  bool reduced = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(narrow ? 390 : 1140, 800);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final provider = GameProvider();
  await provider.api.connect('localhost');
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => provider),
        ChangeNotifierProvider(create: (_) => SettingsProvider()),
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
      ],
      child: MaterialApp(
        theme: ThemeData(
          platform:
              platform ??
              (narrow ? TargetPlatform.android : TargetPlatform.linux),
          pageTransitionsTheme: AppMotion.routes,
          inputDecorationTheme: const InputDecorationTheme(
            filled: true,
            fillColor: Colors.white,
          ),
        ),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
          child: RepaintBoundary(
            key: frame,
            child: AppBackdrop(child: child!),
          ),
        ),
        home: Builder(
          builder: (context) => AppScaffold(
            title: 'Library',
            showBack: false,
            child: TextButton(
              onPressed: () {
                if (jobs) {
                  Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) =>
                          AgentJobsScreen(api: provider.api, jobId: 7),
                    ),
                  );
                } else {
                  GameDetailScreen.open(context, GameSummary.fromJson(summary));
                }
              },
              child: frame == null
                  ? const Text('Open')
                  : const ColoredBox(
                      color: Color(0xff00ff00),
                      child: SizedBox(
                        width: 1000,
                        height: 540,
                        child: Center(child: Text('Open')),
                      ),
                    ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Open'));
}

const _summary = {..._game, 'cover_path': 'cover.jpg', 'cover_revision': 'v1'};
const _cover = CachedNetworkImageProvider(
  'http://localhost:11451/api/files/covers/cover.jpg?t=v1',
);

Future<void> _cacheRed(WidgetTester tester, ImageProvider provider) async {
  final recorder = PictureRecorder();
  Canvas(recorder).drawColor(const Color(0xffff0000), BlendMode.src);
  final picture = recorder.endRecording();
  final image = await tester.runAsync(() => picture.toImage(10, 10));
  picture.dispose();
  imageCache.putIfAbsent(
    provider,
    () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: image!))),
  );
  addTearDown(() => imageCache.evict(provider));
}

Future<List<int>> _pixels(
  WidgetTester tester,
  GlobalKey frame,
  List<Offset> points,
) async {
  final boundary =
      frame.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  return (await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final data = (await image.toByteData())!;
      return [
        for (final point in points)
          data.getUint32(
            (point.dy.floor() * image.width + point.dx.floor()) * 4,
          ),
      ];
    } finally {
      image.dispose();
    }
  }))!;
}

Widget _macApp({
  required Widget home,
  GameProvider? games,
  bool withUpdates = false,
  GlobalKey<NavigatorState>? nav,
  GlobalKey? frame,
}) => MultiProvider(
  providers: [
    if (games != null) ChangeNotifierProvider(create: (_) => games),
    ChangeNotifierProvider(create: (_) => SettingsProvider()),
    ChangeNotifierProvider(create: (_) => ThemeProvider()),
    if (withUpdates)
      ChangeNotifierProvider(create: (_) => ClientUpdateService()),
  ],
  child: MaterialApp(
    navigatorKey: nav,
    theme: ThemeData(
      platform: TargetPlatform.macOS,
      pageTransitionsTheme: AppMotion.routes,
    ),
    builder: (_, child) => RepaintBoundary(
      key: frame,
      child: games == null
          ? ColoredBox(color: Colors.black, child: child)
          : AppBackdrop(child: child!),
    ),
    home: home,
  ),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({'is_admin': true}));

  testWidgets(
    'Mac library actions follow the pane while the sidebar stays fixed',
    (tester) async {
      await http.runWithClient(
        () async {
          final provider = GameProvider();
          await provider.api.connect('localhost');
          await provider.loadGames();
          await tester.pumpWidget(
            _macApp(games: provider, home: const HomeScreen()),
          );
          await tester.pumpAndSettle();
          final sidebar = find.text('我的');
          final add = find.text('新建条目');
          final game = find.text('Pane fixture').last;
          final origin = tester.getCenter(sidebar);
          final offset = tester.getCenter(add) - tester.getCenter(game);
          await tester.tap(sidebar);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 48));
          expect(tester.getCenter(sidebar), origin);
          expect(
            tester.getCenter(add).dx - tester.getCenter(game).dx,
            closeTo(offset.dx, .01),
          );
          await tester.pumpAndSettle();
          expect(add, findsNothing);
          await tester.tap(find.text('游戏库'));
          await tester.pumpAndSettle();
          await tester.tap(find.byTooltip('多选'));
          await tester.pumpAndSettle();
          await tester.tap(game);
          await tester.pumpAndSettle();
          expect(find.text('刮削'), findsOneWidget);
          await tester.tap(sidebar);
          await tester.pumpAndSettle();
          expect(find.text('刮削'), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 11));
        },
        () => MockClient((req) async {
          if (req.url.path == '/api/games' &&
              req.url.queryParameters['page'] == '1') {
            return _reply([
              {'id': 1, 'name': 'Pane fixture'},
            ]);
          }
          return _reply([]);
        }),
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'Mac profile and nested settings reveal wallpaper rather than the previous menu',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final frame = GlobalKey();
      final nav = GlobalKey<NavigatorState>();
      const underlay = Color(0xff00ff00);
      await http.runWithClient(() async {
        final provider = GameProvider();
        await provider.api.connect('localhost');
        await tester.pumpWidget(
          _macApp(
            nav: nav,
            frame: frame,
            games: provider,
            withUpdates: true,
            home: const Material(color: underlay, child: ProfileScreen()),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('设置'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 130));
        final settings = find.byType(SettingsScreen);
        final left = tester.getTopLeft(settings).dx;
        expect(left, inExclusiveRange(0, 640));
        final pixels = await _pixels(tester, frame, [
          Offset(left + 7, 550),
          Offset(left / 3, 550),
        ]);
        expect(
          pixels.last,
          0x00ff00ff,
          reason: 'exposed profile removed too early',
        );
        expect(
          pixels.first,
          isNot(0x00ff00ff),
          reason: 'profile visible through settings',
        );
        await tester.pumpAndSettle();
        final menu = find.text('窗口行为');
        await tester.tap(menu);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 130));
        final window = find.byType(AppScaffold);
        final before = tester.getTopLeft(window).dx;
        expect(before, inExclusiveRange(0, 380));
        const sample = [Offset(390, 330), Offset(404, 355), Offset(460, 390)];
        final push = await _pixels(tester, frame, sample);
        await tester.pumpAndSettle();
        final wallpaper = await _pixels(tester, frame, sample);
        expect(
          push,
          wallpaper,
          reason: 'old menu leaked into the window settings page',
        );
        nav.currentState!.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 65));
        expect(tester.getTopLeft(window).dx, inExclusiveRange(0, 380));
        expect(await _pixels(tester, frame, sample), wallpaper);
        await tester.pumpAndSettle();
        expect(menu, findsOneWidget);
        nav.currentState!.pop();
        await tester.pumpAndSettle();
        expect(find.byType(ProfileScreen), findsOneWidget);
      }, () => MockClient((_) async => http.Response('', 503)));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'Mac connection replacements and logout do not show the previous screen under the new one',
    (tester) async {
      final nav = GlobalKey<NavigatorState>();
      final frame = GlobalKey();
      await tester.pumpWidget(
        _macApp(
          nav: nav,
          frame: frame,
          home: const ColoredBox(color: Color(0xffff0000)),
        ),
      );
      nav.currentState!.pushReplacement(
        MaterialPageRoute<void>(
          builder: (_) => const ColoredBox(color: Color(0x9900ff00)),
        ),
      );
      const sample = [Offset(450, 300)];
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect((await _pixels(tester, frame, sample)).single, 0x009900ff);
      await tester.pumpAndSettle();
      nav.currentState!.pushAndRemoveUntil(
        MaterialPageRoute<void>(builder: (_) => const SizedBox.expand()),
        (_) => false,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect((await _pixels(tester, frame, sample)).single, 0x000000ff);
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'Mac rapid navigation never composites two translucent page bodies together',
    (tester) async {
      final nav = GlobalKey<NavigatorState>();
      final frame = GlobalKey();
      await tester.pumpWidget(
        _macApp(
          nav: nav,
          frame: frame,
          home: const ColoredBox(color: Color(0x99ff0000)),
        ),
      );
      nav.currentState!.push(
        MaterialPageRoute<bool>(
          builder: (_) => const ColoredBox(color: Color(0x9900ff00)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 70));
      nav.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => const ColoredBox(color: Color(0x990000ff)),
        ),
      );
      await tester.pump();
      final row = [for (var x = 0; x < 800; x += 4) Offset(x.toDouble(), 300)];
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        final pixels = await _pixels(tester, frame, row);
        for (final rgba in pixels) {
          final channels = [rgba >> 24, (rgba >> 16) & 255, (rgba >> 8) & 255];
          expect(
            channels.where((c) => c > 20),
            hasLength(1),
            reason: 'gap or overlap on frame $i',
          );
        }
      }
      await tester.pumpAndSettle();
      nav.currentState!.pop();
      await tester.pumpAndSettle();
      expect(
        (await _pixels(tester, frame, [const Offset(200, 300)])).single,
        0x009900ff,
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'Mac category actions move with their own page instead of flying across menus',
    (tester) async {
      await http.runWithClient(
        () async {
          final provider = GameProvider();
          await provider.api.connect('localhost');
          await tester.pumpWidget(
            _macApp(
              games: provider,
              home: PlatformCategoriesScreen(api: provider.api),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Mac fixture'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 95));
          final page = find.byType(PlatformRulesScreen);
          final action = find.descendant(of: page, matching: find.text('添加规则'));
          expect(action, findsOneWidget);
          final local = tester.getCenter(action) - tester.getTopLeft(page);
          expect(tester.getTopLeft(page).dx, greaterThan(0));
          await tester.pumpAndSettle();
          expect(tester.getCenter(action).dx, closeTo(local.dx, .01));
          Navigator.of(tester.element(page)).pop();
          await tester.pumpAndSettle();
        },
        () => MockClient(
          (_) async => _reply([
            {'id': 1, 'name': 'Mac fixture'},
          ]),
        ),
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'Mac slide hides library pixels and reveals warm artwork only in place',
    (tester) async {
      final frame = GlobalKey();
      final response = Completer<http.Response>();
      await _cacheRed(tester, _cover);
      await _cacheRed(
        tester,
        const NetworkImage(
          'http://localhost:11451/api/files/backgrounds/bg.jpg?t=v1-1',
        ),
      );
      Future<List<int>> pixels(List<Offset> points) =>
          _pixels(tester, frame, points);

      await http.runWithClient(() async {
        await _mount(
          tester,
          platform: TargetPlatform.macOS,
          summary: _summary,
          frame: frame,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 110));
        response.complete(
          _reply({..._summary, 'bg_path': 'bg.jpg', 'updated_at': 'v1'}),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 105));
        final detail = find.byType(GameDetailScreen);
        final art = find.descendant(
          of: detail,
          matching: find.byType(RawImage),
        );
        expect(tester.getTopLeft(detail).dx, greaterThan(0));
        expect(find.text('Summer'), findsOneWidget);
        expect(art, findsNWidgets(2));
        List<Offset> centers() => [
          tester.getCenter(art.first),
          tester.getCenter(art.last),
        ];
        final moving = await pixels([...centers(), const Offset(520, 530)]);
        expect(
          moving.last,
          isNot(0x00ff00ff),
          reason: 'library visible through the incoming detail',
        );
        for (final pixel in moving.take(2)) {
          expect(
            (pixel >> 16) & 255,
            greaterThan(160),
            reason: 'artwork was painted during the slide',
          );
        }
        final duration = ModalRoute.of(
          tester.element(detail),
        )!.transitionDuration;
        await tester.pump(duration - const Duration(milliseconds: 215));
        await tester.pump(const Duration(milliseconds: 1));
        final settled = centers();
        expect(tester.getTopLeft(detail).dx, 0);
        await tester.pump(const Duration(milliseconds: 80));
        for (final pixel in await pixels(centers())) {
          expect((pixel >> 16) & 255, inExclusiveRange(0, 220));
        }
        await tester.pumpAndSettle();
        expect(centers(), settled);
        expect(await pixels(centers()), [0xff0000ff, 0xff0000ff]);
        Navigator.of(tester.element(detail)).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 45));
        expect(await pixels(centers()), [0xff0000ff, 0xff0000ff]);
        await tester.pumpAndSettle();
        expect(find.text('Open'), findsOneWidget);
      }, () => MockClient((_) => response.future));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'narrow Mac waits for a late banner decision before showing the cover',
    (tester) async {
      final frame = GlobalKey();
      final response = Completer<http.Response>();
      await _cacheRed(tester, _cover);
      await http.runWithClient(() async {
        await _mount(
          tester,
          narrow: true,
          platform: TargetPlatform.macOS,
          summary: _summary,
          frame: frame,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 750));
        await tester.pump(AppMotion.normal);
        final art = find.byType(RawImage);
        final pending = tester.getCenter(art);
        expect(
          (await _pixels(tester, frame, [pending])).single,
          isNot(0xff0000ff),
        );
        response.complete(_reply(_summary));
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final position = tester.getCenter(art);
        expect(position.dy, lessThan(pending.dy));
        await tester.pumpAndSettle();
        expect(tester.getCenter(art), position);
        expect((await _pixels(tester, frame, [position])).single, 0xff0000ff);
      }, () => MockClient((_) => response.future));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'Mac reduced motion skips both the slide and cover fade',
    (tester) async {
      final frame = GlobalKey();
      await _cacheRed(tester, _cover);
      await http.runWithClient(() async {
        await _mount(
          tester,
          platform: TargetPlatform.macOS,
          summary: _summary,
          frame: frame,
          reduced: true,
        );
        await tester.pump();
        await tester.pump();
        expect(tester.getTopLeft(find.byType(GameDetailScreen)), Offset.zero);
        final position = tester.getCenter(find.byType(RawImage));
        expect((await _pixels(tester, frame, [position])).single, 0xff0000ff);
      }, () => MockClient((_) async => _reply(_summary)));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'a slow route keeps its wallpaper and shows only local progress',
    (tester) async {
      final nav = GlobalKey<NavigatorState>();
      final frame = GlobalKey();
      final pending = Completer<http.Response>();
      await http.runWithClient(() async {
        final provider = GameProvider();
        await provider.api.connect('localhost');
        await tester.pumpWidget(
          ChangeNotifierProvider(
            create: (_) => ThemeProvider(),
            child: MaterialApp(
              navigatorKey: nav,
              theme: ThemeData(
                platform: TargetPlatform.android,
                pageTransitionsTheme: AppMotion.routes,
              ),
              builder: (_, child) => RepaintBoundary(
                key: frame,
                child: AppBackdrop(child: child!),
              ),
              home: const AppBackdrop(child: ColoredBox(color: Colors.red)),
            ),
          ),
        );
        await tester.pumpAndSettle();
        Future<int> background() async {
          final boundary =
              frame.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          return (await tester.runAsync(() async {
            final image = await boundary.toImage();
            try {
              final pixels = (await image.toByteData())!;
              return pixels.getUint32(
                (image.width * (image.height - 4) + image.width ~/ 2) * 4,
              );
            } finally {
              image.dispose();
            }
          }))!;
        }

        nav.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => BackupScreen(api: provider.api),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));
        expect(find.text('服务端上的备份'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        final duringPush = await background();
        await tester.pump(const Duration(milliseconds: 150));
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        expect(await background(), duringPush);
        nav.currentState!.pop();
        await tester.pumpAndSettle();
        pending.complete(_reply({'backups': []}));
        await tester.pump();
        expect(tester.takeException(), isNull);
      }, () => MockClient((_) => pending.future));
    },
  );

  for (final narrow in [true, false]) {
    testWidgets(
      'library preview stays visible on a mid-push response (narrow: $narrow)',
      (tester) async {
        final pending = Completer<http.Response>();
        var calls = 0;
        await http.runWithClient(
          () async {
            await _mount(tester, narrow: narrow);
            await tester.idle();
            expect(calls, 1);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 220));
            expect(find.text('Summer'), findsOneWidget);
            expect(find.text('Studio'), findsOneWidget);
            expect(find.byType(LinearProgressIndicator), findsNothing);
            expect(find.byType(CircularProgressIndicator), findsNothing);
            expect(find.byType(GameDescription), findsNothing);
            expect(
              tester
                  .widget<AppActionButton>(find.byType(AppActionButton).first)
                  .onPressed,
              isNull,
            );
            final title = tester.element(find.text('Summer'));
            final header = tester.element(
              find.descendant(
                of: find.byType(GameDetailScreen),
                matching: find.byType(AppPageHeader),
              ),
            );
            pending.complete(_reply({..._game, 'description': 'Ready'}));
            await tester.pump();
            await tester.pump();
            expect(tester.element(find.text('Summer')), same(title));
            expect(
              tester.element(
                find.descendant(
                  of: find.byType(GameDetailScreen),
                  matching: find.byType(AppPageHeader),
                ),
              ),
              same(header),
            );
            final body = find.byType(GameDescription);
            expect(body, findsOneWidget);
            expect(
              tester
                  .widgetList<Opacity>(
                    find.ancestor(of: body, matching: find.byType(Opacity)),
                  )
                  .every((o) => o.opacity > .8),
              isTrue,
            );
            await tester.pumpAndSettle();
            expect(calls, 1);
            expect(tester.takeException(), isNull);
          },
          () => MockClient((req) {
            expect(req.url.path, '/api/games/42');
            calls++;
            return pending.future;
          }),
        );
      },
    );
  }

  testWidgets('download hover stays inside the directory outline', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'local_download_dir': '/games'});
    await http.runWithClient(
      () async {
        await _mount(tester);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('下载游戏'));
        await tester.tap(find.text('下载游戏'));
        await tester.pumpAndSettle();

        final path = find.text('/games');
        final help = find.text('默认使用设置中的游戏下载目录');
        final field = tester.getRect(
          find.ancestor(of: path, matching: find.byType(InputDecorator)),
        );
        final boundary = tester
            .element(path)
            .findAncestorRenderObjectOfType<RenderRepaintBoundary>()!;
        Future<(int, int)> colors() async {
          return (await tester.runAsync(() async {
            final image = await boundary.toImage();
            try {
              final data = (await image.toByteData())!;
              int pixel(Offset point) {
                final p = boundary.globalToLocal(point);
                return data.getUint32(
                  (p.dy.floor() * image.width + p.dx.floor()) * 4,
                );
              }

              return (
                pixel(field.bottomCenter - const Offset(0, 5)),
                pixel(Offset(field.right - 24, tester.getCenter(help).dy)),
              );
            } finally {
              image.dispose();
            }
          }))!;
        }

        final idle = await colors();
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: tester.getCenter(path));
        await tester.pumpAndSettle();
        final hover = await colors();
        expect(hover.$1, isNot(idle.$1));
        expect(hover.$2, idle.$2);
        await mouse.moveTo(tester.getCenter(help));
        await tester.pumpAndSettle();
        expect(await colors(), idle);
        await tester.tap(help);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('开始下载'), findsOneWidget);
        await mouse.removePointer();
      },
      () => MockClient(
        (_) async => _reply({
          ..._game,
          'versions': [
            {
              'id': 1,
              'platform': 'PC',
              'filename': 'Summer.zip',
              'file_size': 1024,
            },
          ],
        }),
      ),
    );
  });

  testWidgets('returning from an edit refreshes details in place', (
    tester,
  ) async {
    final refresh = Completer<http.Response>();
    var calls = 0;
    await http.runWithClient(
      () async {
        await _mount(tester);
        await tester.pumpAndSettle();
        final description = find.byType(GameDescription);
        final original = tester.element(description);
        await tester.tap(find.text('编辑'));
        await tester.pumpAndSettle();
        Navigator.pop(tester.element(find.byType(GameEditScreen)), true);
        await tester.pumpAndSettle();
        expect(calls, 2);
        expect(tester.element(description), same(original));
        expect(
          tester.widget<GameDescription>(description).description,
          'Before',
        );
        refresh.complete(_reply({..._game, 'description': 'After'}));
        await tester.pumpAndSettle();
        expect(tester.element(description), same(original));
        expect(
          tester.widget<GameDescription>(description).description,
          'After',
        );
      },
      () => MockClient((req) async {
        if (req.url.path.endsWith('/profile/me')) {
          return _reply({'is_admin': true, 'id': 1});
        }
        if (req.url.path != '/api/games/42') return _reply([]);
        if (++calls == 1) return _reply({..._game, 'description': 'Before'});
        return refresh.future;
      }),
    );
  });

  testWidgets(
    'pending job details never show legacy pagination before the result view',
    (tester) async {
      final pending = Completer<http.Response>();
      await http.runWithClient(() async {
        await _mount(tester, jobs: true, narrow: true);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('下一页'), findsNothing);
        final header = tester.element(find.byType(AppBar));
        pending.complete(
          _reply({
            'id': 7,
            'status': 'completed',
            'kind': 'game',
            'items': [],
            'item_counts': {},
          }),
        );
        await tester.pumpAndSettle();
        expect(tester.element(find.byType(AppBar)), same(header));
        expect(find.text('任务详情'), findsOneWidget);
        expect(find.text('下一页'), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      }, () => MockClient((_) => pending.future));
    },
  );
}
