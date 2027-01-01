/// System tray service — minimize to tray on close.
/// Desktop clients using tray_manager.
/// Pattern based on PiliPlus implementation.
library;

import "dart:io" show File, Platform;
import "dart:typed_data";
import "dart:ui" as ui;

import "package:flutter/services.dart" show rootBundle;
import "package:path_provider/path_provider.dart";
import "package:tray_manager/tray_manager.dart";
import "package:window_manager/window_manager.dart";

class TrayService with TrayListener {
  bool _enabled = false;
  bool _initialized = false;
  void Function()? _onQuit;

  bool get isEnabled => _enabled;

  Future<void> init({required void Function() onQuit}) async {
    if (_initialized) return;
    _onQuit = onQuit;

    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) return;

    trayManager.addListener(this);

    if (Platform.isMacOS) {
      await trayManager.setIcon('assets/icon.png');
    } else {
      String iconPath = '';
      try {
        final dir = await getTemporaryDirectory();
        final iconFile = File("${dir.path}/sena_tray_asset.png");
        await iconFile.writeAsBytes(await _loadTrayIcon(), flush: true);
        iconPath = iconFile.path;
      } catch (_) {}
      await trayManager.setIcon(iconPath);
    }
    if (Platform.isWindows) {
      await trayManager.setToolTip("Sena Repo");
    }

    final menu = Menu(items: [
      MenuItem(key: "show", label: "打开主界面"),
      MenuItem.separator(),
      MenuItem(key: "exit", label: "退出"),
    ]);
    await trayManager.setContextMenu(menu);

    _initialized = true;
  }

  Future<void> _showMainWindow() async {
    if (await windowManager.isMinimized()) {
      await windowManager.restore();
    }
    await windowManager.show();
    await windowManager.focus();
  }

  Future<Uint8List> _loadTrayIcon() async {
    try {
      final data = await rootBundle.load("assets/icon.png");
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: 64,
        targetHeight: 64,
      );
      final frame = await codec.getNextFrame();
      final byteData = await frame.image.toByteData(
        format: ui.ImageByteFormat.png,
      );
      return byteData!.buffer.asUint8List(
        byteData.offsetInBytes,
        byteData.lengthInBytes,
      );
    } catch (_) {
      return _genIcon();
    }
  }

  Future<Uint8List> _genIcon() async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    const size = 32.0;
    final paint = ui.Paint()..color = const ui.Color(0xFF7C3AED);
    canvas.drawRRect(
      ui.RRect.fromRectAndRadius(
        const ui.Rect.fromLTWH(0, 0, size, size),
        const ui.Radius.circular(6),
      ),
      paint,
    );
    final picture = recorder.endRecording();
    final img = await picture.toImage(size.toInt(), size.toInt());
    final byteData = await img.toByteData(format: ui.ImageByteFormat.png);
    return byteData!.buffer.asUint8List(
      byteData.offsetInBytes,
      byteData.lengthInBytes,
    );
  }

  @override
  void onTrayIconMouseDown() {
    _showMainWindow();
  }

  @override
  void onTrayIconRightMouseDown() {
    if (Platform.isWindows || Platform.isMacOS) {
      trayManager.popUpContextMenu();
    }
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case "show":
        _showMainWindow();
      case "exit":
        _onQuit?.call();
    }
  }

  Future<void> setEnabled(bool enabled) async {
    _enabled = enabled;
  }

  Future<void> dispose() async {
    trayManager.removeListener(this);
    await trayManager.destroy();
    await windowManager.setPreventClose(false);
  }
}
