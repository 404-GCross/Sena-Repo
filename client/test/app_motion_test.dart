import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sena_repo/widgets/app_dialog.dart';
import 'package:sena_repo/widgets/app_motion.dart';
import 'package:sena_repo/widgets/app_shell.dart' show PagePending;
import 'package:sena_repo/widgets/library_motion.dart';

const _library = ValueKey('library');
const _details = ValueKey('details');

Future<NavigatorState> _openDetails(
  WidgetTester tester,
  TargetPlatform platform,
) async {
  final key = GlobalKey<NavigatorState>();
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(
        platform: platform,
        pageTransitionsTheme: AppMotion.routes,
      ),
      navigatorKey: key,
      home: const Scaffold(key: _library),
    ),
  );
  final navigator = key.currentState!;
  navigator.push(
    MaterialPageRoute<void>(builder: (_) => const Scaffold(key: _details)),
  );
  await tester.pump();
  return navigator;
}

Future<void> _back(
  WidgetTester tester,
  String method, [
  double? progress,
]) async {
  const channel = SystemChannels.backGesture;
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    channel.name,
    channel.codec.encodeMethodCall(
      MethodCall(
        method,
        progress == null
            ? null
            : {
                'touchOffset': [5.0, 250.0],
                'progress': progress,
                'swipeEdge': 0,
              },
      ),
    ),
    (_) {},
  );
  await tester.pump();
}

void main() {
  testWidgets('page push and reversal move both layers without jumping', (
    tester,
  ) async {
    final nav = await _openDetails(tester, TargetPlatform.android);
    await tester.pump(const Duration(milliseconds: 110));
    final x = tester.getTopLeft(find.byKey(_details)).dx;
    expect(x, inExclusiveRange(0, 800));
    expect(
      tester.getTopLeft(find.byKey(_library)).dx,
      closeTo(-.3 * (800 - x), 1),
    );
    nav.pop();
    await tester.pump();
    expect(tester.getTopLeft(find.byKey(_details)).dx, closeTo(x, 1));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.byKey(_library)), Offset.zero);
  });

  testWidgets(
    'Mac routes clip at the visible edge during push, early reversal and a cancelled swipe',
    (tester) async {
      final nav = await _openDetails(tester, TargetPlatform.macOS);
      void checkEdge() {
        final x = tester.getTopLeft(find.byKey(_details)).dx;
        expect(x, inExclusiveRange(0, 800));
        final clips = find.ancestor(
          of: find.byKey(_library),
          matching: find.byType(ClipRect),
        );
        final exposed = tester
            .widgetList<ClipRect>(clips)
            .where((c) => c.clipper != null);
        expect(
          exposed.single.clipper!.getClip(const Size(800, 600)).right,
          closeTo(x, .01),
        );
      }

      await tester.pump(const Duration(milliseconds: 98));
      checkEdge();
      nav.pop();
      await tester.pump();
      checkEdge();
      await tester.pump(const Duration(milliseconds: 30));
      checkEdge();
      await tester.pumpAndSettle();
      nav.push(
        MaterialPageRoute<bool>(builder: (_) => const Scaffold(key: _details)),
      );
      await tester.pumpAndSettle();
      final drag = await tester.startGesture(const Offset(2, 250));
      await drag.moveBy(const Offset(30, 0));
      await tester.pump();
      await drag.moveBy(const Offset(210, 0));
      await tester.pump();
      expect(nav.userGestureInProgress, isTrue);
      checkEdge();
      await drag.cancel();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.byKey(_details)), Offset.zero);
      nav.pop(true);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.byKey(_library)), Offset.zero);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'Android back gesture can cancel, then commit at the dragged position',
    (tester) async {
      final nav = await _openDetails(tester, TargetPlatform.android);
      await tester.pumpAndSettle();
      for (final cancel in [true, false]) {
        await _back(tester, 'startBackGesture', 0);
        await _back(tester, 'updateBackGestureProgress', .4);
        expect(nav.userGestureInProgress, isTrue);
        expect(tester.getTopLeft(find.byKey(_details)).dx, closeTo(320, 1));
        await _back(tester, cancel ? 'cancelBackGesture' : 'commitBackGesture');
        expect(tester.getTopLeft(find.byKey(_details)).dx, closeTo(320, 1));
        await tester.pumpAndSettle();
        expect(nav.userGestureInProgress, isFalse);
        expect(
          tester.getTopLeft(find.byKey(cancel ? _details : _library)),
          Offset.zero,
        );
      }
      expect(nav.canPop(), isFalse);
    },
  );

  testWidgets('wide windows have a short page transition', (tester) async {
    await _openDetails(tester, TargetPlatform.windows);
    await tester.pump(const Duration(milliseconds: 20));
    expect(
      tester.getTopLeft(find.byKey(_details)).dx,
      inExclusiveRange(0, 120),
    );
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.byKey(_details)), Offset.zero);
  });

  testWidgets(
    'Mac sidebar changes keep adjacent panes joined during quick switches',
    (tester) async {
      final selected = ValueNotifier(0);
      addTearDown(selected.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.macOS),
          home: Scaffold(
            body: Row(
              children: [
                const SizedBox(width: 76),
                Expanded(
                  child: ValueListenableBuilder<int>(
                    valueListenable: selected,
                    builder: (_, index, _) => MotionTabStack(
                      desktop: true,
                      index: index,
                      children: const [
                        Align(key: ValueKey(0), child: TextField()),
                        ColoredBox(key: ValueKey(1), color: Colors.green),
                        ColoredBox(key: ValueKey(2), color: Colors.blue),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      Finder tab(int i) => find.byKey(ValueKey(i));
      await tester.enterText(find.byType(TextField), 'retained');
      Future<void> checkFrames(int frames) async {
        for (var i = 0; i < frames; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          final panels = [
            for (var j = 0; j < 3; j++)
              if (tab(j).evaluate().isNotEmpty) tester.getRect(tab(j)),
          ]..sort((a, b) => a.left.compareTo(b.left));
          expect(panels.first.left, lessThanOrEqualTo(76.01));
          expect(panels.last.right, greaterThanOrEqualTo(799.99));
          for (var j = 1; j < panels.length; j++) {
            expect(
              panels[j].left,
              closeTo(panels[j - 1].right, .01),
              reason: 'overlap or gap on frame $i',
            );
          }
        }
      }

      selected.value = 2;
      await tester.pump();
      await checkFrames(4);
      expect(tab(1), findsNothing);
      final position = tester.getTopLeft(tab(2));
      selected.value = 0;
      await tester.pump();
      expect(tester.getTopLeft(tab(2)), position);
      await checkFrames(2);
      selected.value = 1;
      await tester.pump();
      await checkFrames(24);
      expect(tab(0), findsNothing);
      expect(tab(2), findsNothing);
      expect(tester.getTopLeft(tab(1)), const Offset(76, 0));
      selected.value = 0;
      await tester.pumpAndSettle();
      expect(find.text('retained'), findsOneWidget);
    },
  );

  testWidgets(
    'rapid tab reversal preserves field contents and never taps the outgoing page',
    (tester) async {
      final selected = ValueNotifier(0);
      addTearDown(selected.dispose);
      int taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<int>(
              valueListenable: selected,
              builder: (_, index, _) => MotionTabStack(
                index: index,
                desktop: false,
                children: [
                  GestureDetector(
                    key: _library,
                    onTap: () => taps++,
                    behavior: HitTestBehavior.opaque,
                    child: const Align(
                      alignment: Alignment.topCenter,
                      child: TextField(),
                    ),
                  ),
                  const ColoredBox(key: _details, color: Colors.white),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), 'remember me');
      selected.value = 1;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 70));
      final x = tester.getTopLeft(find.byKey(_library)).dx;
      expect(x, lessThan(0));
      expect(tester.getTopLeft(find.byKey(_details)).dx, greaterThan(0));
      await tester.tapAt(const Offset(40, 300));
      expect(taps, 0);
      selected.value = 0;
      await tester.pump();
      expect(tester.getTopLeft(find.byKey(_library)).dx, closeTo(x, 1));
      await tester.pumpAndSettle();
      expect(find.text('remember me'), findsOneWidget);
      expect(find.byKey(_details), findsNothing);
      await tester.tapAt(const Offset(40, 300));
      expect(taps, 1);
    },
  );

  testWidgets('a scroll cancels the card press and finishes the stagger', (
    tester,
  ) async {
    var opens = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LibraryEntrance(
            child: ListView.builder(
              itemCount: 80,
              itemExtent: 120,
              itemBuilder: (_, i) => LibraryCardMotion(
                index: i,
                onTap: () => opens++,
                builder: (_) =>
                    ColoredBox(key: ValueKey(i), color: Colors.green),
              ),
            ),
          ),
        ),
      ),
    );
    final card = find.byKey(const ValueKey(2));
    final gesture = await tester.startGesture(const Offset(150, 300));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 70));
    expect(tester.getTopLeft(card).dx, greaterThan(0));
    await gesture.moveBy(const Offset(0, -80));
    await tester.pump();
    expect(tester.getTopLeft(find.byKey(const ValueKey(3))).dx, closeTo(0, .1));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.getTopLeft(card).dx, closeTo(0, .1));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(opens, 0);
    final tap = await tester.startGesture(tester.getCenter(card));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.getTopLeft(card).dx, greaterThan(10));
    await tap.up();
    expect(opens, 1);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(card).dx, closeTo(0, .1));
  });

  testWidgets(
    'passive progress waits for route settlement and a grace period',
    (tester) async {
      final key = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: key,
          theme: ThemeData(
            platform: TargetPlatform.android,
            pageTransitionsTheme: AppMotion.routes,
          ),
          home: const Scaffold(),
        ),
      );
      key.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: PagePending()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      key.currentState!.pop();
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNothing);
    },
  );

  testWidgets(
    'reduced motion skips routes, sheets and dialogs without losing modal behavior',
    (tester) async {
      tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      final nav = await _openDetails(tester, defaultTargetPlatform);
      await tester.pump();
      expect(tester.getTopLeft(find.byKey(_details)), Offset.zero);
      final context = tester.element(find.byKey(_details));
      expect(ModalRoute.of(context)!.transitionDuration, Duration.zero);
      expect(ModalRoute.of(context)!.reverseTransitionDuration, Duration.zero);
      expect(AppMotion.sheet(context).duration, Duration.zero);
      final result = showAppDialog<int>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, 7),
              child: const Text('OK'),
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.tapAt(const Offset(3, 3));
      await tester.pump();
      expect(find.text('OK'), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pump();
      expect(await result, 7);
      nav.pop();
      await tester.pumpAndSettle();
      expect(find.byKey(_library), findsOneWidget);
    },
    variant: const TargetPlatformVariant(<TargetPlatform>{
      TargetPlatform.android,
      TargetPlatform.macOS,
    }),
  );
}
