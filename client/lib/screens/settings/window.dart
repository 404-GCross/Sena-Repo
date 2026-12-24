part of '../settings_screen.dart';

class _WindowBehaviorPage extends StatefulWidget {
  const _WindowBehaviorPage();
  @override
  State<_WindowBehaviorPage> createState() => _WindowBehaviorPageState();
}

class _WindowBehaviorPageState extends State<_WindowBehaviorPage> {
  bool _trayEnabled = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    if (mounted) {
      setState(() {
        _trayEnabled = prefs.getBool("minimize_to_tray") ?? false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      title: "窗口行为",
      subtitle: "桌面客户端的窗口与托盘行为",
      leading: const Icon(Icons.window_outlined, size: 24),
      scrollable: false,
      padding: EdgeInsets.zero,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _sectionTitle("窗口行为"),
          const SizedBox(height: 8),
          AppTileGroup(
            radius: 14,
            child: SwitchListTile(
              secondary: const Icon(Icons.window_outlined),
              title: const Text("关闭时最小化到托盘", style: TextStyle(fontSize: 14)),
              subtitle: Text(
                _trayEnabled ? "点击关闭按钮时隐藏到系统托盘" : "点击关闭按钮直接退出",
                style: AppText.label.copyWith(color: hintColor(context)),
              ),
              value: _trayEnabled,
              onChanged: (v) async {
                setState(() => _trayEnabled = v);
                await SharedPreferences.getInstance().then(
                  (p) => p.setBool("minimize_to_tray", v),
                );
              },
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  Widget _sectionTitle(String t) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
        child: Row(
          children: [
            Container(
              width: 3,
              height: 16,
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primary,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 8),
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
}
