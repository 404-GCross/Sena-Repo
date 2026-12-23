import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sena_repo/widgets/app_shell.dart';
import 'package:sena_repo/widgets/patch_configuration_dialog.dart';
import 'package:sena_repo/widgets/steam_library_path.dart';
import 'package:sena_repo/widgets/steam_patch_layout.dart';

void main() {
  testWidgets(
    'Steam path popup fits both edges and stays open across the gap',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(280, 210);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final path = '/library/${'long-directory/' * 40}steamapps';
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      for (final bottom in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: bottom ? Alignment.bottomRight : Alignment.topRight,
                child: SizedBox(
                  width: 100,
                  child: SteamLibraryPath(path: path, enabled: true),
                ),
              ),
            ),
          ),
        );
        final target = tester.getRect(find.byType(SteamLibraryPath));
        await mouse.moveTo(target.center);
        await tester.pumpAndSettle();
        final popup = tester.getRect(find.byType(AppSurface));
        expect(popup.left, greaterThanOrEqualTo(0));
        expect(popup.right, lessThanOrEqualTo(280));
        expect(popup.top, greaterThanOrEqualTo(0));
        expect(popup.bottom, lessThanOrEqualTo(210));
        if (bottom) {
          expect(popup.bottom, lessThan(target.top));
        } else {
          expect(popup.top, greaterThan(target.bottom));
        }
        final copy = find.byTooltip('复制路径');
        await mouse.moveTo(tester.getCenter(copy));
        await tester.pump(const Duration(milliseconds: 250));
        expect(copy.hitTestable(), findsOneWidget);
        expect(
          tester.widget<SelectableText>(find.byType(SelectableText)).data,
          path,
        );
        await mouse.moveTo(Offset.zero);
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byType(SelectableText), findsNothing);
        expect(tester.takeException(), isNull);
      }
      await mouse.removePointer();
    },
  );

  testWidgets(
    'open Steam popup repositions on resize and closes on path change',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 600);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      Widget library(String path) => MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.only(left: 100, top: 160),
            child: SteamLibraryPath(path: path, enabled: true),
          ),
        ),
      );
      await tester.pumpWidget(library('/games'));
      final target = tester.getRect(find.byType(SteamLibraryPath));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: target.center);
      await tester.pumpAndSettle();
      final panel = find.byType(AppSurface);
      expect(tester.getRect(panel).top, greaterThan(target.bottom));
      tester.view.physicalSize = const Size(320, 210);
      await tester.pumpAndSettle();
      expect(tester.getRect(panel).bottom, lessThan(target.top));
      expect(tester.getRect(panel).right, lessThanOrEqualTo(320));
      await tester.pumpWidget(library('/other'));
      await tester.pumpAndSettle();
      expect(panel, findsNothing);
      expect(find.text('/other'), findsOneWidget);
      await mouse.removePointer();
    },
  );

  testWidgets('short narrow window scrolls from library to last patch', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    tester.view.physicalSize = const Size(600, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SteamPatchLayout(
            controls: const SizedBox(height: 380, child: Text('library')),
            results: (stacked) => Column(
              children: [
                Text('$stacked'),
                const SizedBox(height: 400),
                const Text('last'),
              ],
            ),
          ),
        ),
      ),
    );
    expect(find.text('last').hitTestable(), findsNothing);
    await tester.dragFrom(const Offset(120, 180), const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(find.text('last').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'missing local directory disables smart only, manual keeps current game',
    (tester) async {
      PatchConfigurationMode? selected;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              child: const Text('规则待配置'),
              onPressed: () async {
                selected = await showDialog<PatchConfigurationMode>(
                  context: context,
                  builder: (_) => PatchConfigurationDialog(
                    game: 'DRACU-RIOT!',
                    appId: '1340140',
                    filename: 'sample.zip',
                    unavailableReason: Future.value('本地目录不可读'),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.tap(find.text('规则待配置'));
      await tester.pumpAndSettle();
      expect(find.textContaining('1340140'), findsOneWidget);
      await tester.tap(find.text('智能配置'));
      await tester.pumpAndSettle();
      expect(find.text('手动配置'), findsOneWidget);
      await tester.tap(find.text('手动配置'));
      await tester.pumpAndSettle();
      expect(selected, PatchConfigurationMode.manual);
    },
  );
}
