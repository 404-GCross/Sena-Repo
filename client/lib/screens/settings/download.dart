part of '../settings_screen.dart';

class _DownloadSettingsPage extends StatefulWidget {
  const _DownloadSettingsPage();
  @override
  State<_DownloadSettingsPage> createState() => _DownloadSettingsPageState();
}

class _DownloadSettingsPageState extends State<_DownloadSettingsPage> {
  String _downloadDir = "";
  DownloadLayout _layout = DownloadLayout.server;
  String _shortcutDir = "";
  int _maxConcurrent = 3;
  final _speedCtrl = TextEditingController();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _speedCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final service = DownloadService();
    final dir = await service.downloadDir;
    final maxConcurrent = await service.maxConcurrentDownloads;
    final speedLimit = await service.downloadSpeedLimitKbps;
    final layout = await DownloadLayout.load();
    await ShortcutService.loadCustomDesktopDir();
    if (!mounted) return;
    setState(() {
      _downloadDir = dir;
      _layout = layout;
      _shortcutDir = ShortcutService.customDesktopDir ?? "";
      _maxConcurrent = maxConcurrent;
      _speedCtrl.text = speedLimit > 0 ? "$speedLimit" : "";
      _loading = false;
    });
  }

  Future<void> _changeDir() async {
    final result = await FilePicker.platform.getDirectoryPath(
      dialogTitle: "选择下载目录",
    );
    if (result == null) return;
    try {
      await DownloadService().setDownloadDir(result);
      if (mounted) setState(() => _downloadDir = result);
    } catch (e) {
      if (mounted) _toast(context, "保存下载目录失败: $e");
    }
  }

  Future<void> _changeShortcutDir() async {
    final result = await FilePicker.platform.getDirectoryPath(
      dialogTitle: "选择快捷方式存放目录",
    );
    if (result == null) return;
    await ShortcutService.setCustomDesktopDir(result);
    if (mounted) setState(() => _shortcutDir = result);
  }

  Future<void> _changeMaxConcurrent(int value) async {
    await DownloadService().setMaxConcurrentDownloads(value);
    if (mounted) setState(() => _maxConcurrent = value);
  }

  Future<void> _saveSpeedLimit() async {
    final text = _speedCtrl.text.trim();
    final value = text.isEmpty ? 0 : int.tryParse(text);
    if (value == null || value < 0) {
      _toast(context, "请输入有效的限速数值");
      return;
    }
    await DownloadService().setDownloadSpeedLimitKbps(value);
    if (mounted) {
      _toast(context, value > 0 ? "下载限速已设置为 $value KB/s" : "下载限速已关闭");
    }
  }

  @override
  Widget build(BuildContext context) => AppScaffold(
        title: "下载设置",
        subtitle: "管理下载目录、快捷方式、并发数和速度限制",
        leading: const Icon(Icons.download_outlined, size: 24),
        scrollable: false,
        padding: EdgeInsets.zero,
        child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  _sectionTitle("下载目录"),
                  Container(
                    decoration: BoxDecoration(
                      color: cardBg(context),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: cardBorder(context)),
                    ),
                    child: ListTile(
                      leading: const Icon(Icons.folder_outlined),
                      title: Text(
                        _loading ? '' : _downloadDir.isEmpty ? "未设置" : _downloadDir,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: TextButton.icon(
                        onPressed: _loading ? null : _changeDir,
                        icon: const Icon(Icons.edit, size: 16),
                        label: const Text("更改"),
                      ),
                    ),
                  ),
                  ListTile(
                    title: const Text('安装目录结构'),
                    subtitle: Text(_loading ? '' : _layout == DownloadLayout.server ? '保留所选版本在游戏库中的相对路径' : '使用游戏资料中的会社名和作品名'),
                    trailing: DropdownButton<DownloadLayout>(
                      value: _loading ? null : _layout,
                      items: [for (final option in DownloadLayout.values) DropdownMenuItem(value: option, child: Text(option.label))],
                      onChanged: _loading ? null : (value) async {
                        if (value == null) return;
                        try {
                          await value.save();
                          if (mounted) setState(() => _layout = value);
                        } catch (e) {
                          if (context.mounted) await showFeedbackDialog(context, '$e', title: '保存下载设置失败', error: true);
                        }
                      },
                    ),
                  ),
                  if (Platform.isWindows) ...[
                    const SizedBox(height: 12),
                    Container(
                      decoration: BoxDecoration(
                        color: cardBg(context),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: cardBorder(context)),
                      ),
                      child: ListTile(
                        leading: const Icon(Icons.desktop_windows),
                        title: Text(
                          _loading ? '' : _shortcutDir.isEmpty ? "桌面" : _shortcutDir,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: const Text("快捷方式存放目录"),
                        trailing: TextButton.icon(
                          onPressed: _loading ? null : _changeShortcutDir,
                          icon: const Icon(Icons.edit, size: 16),
                          label: const Text("更改"),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 20),
                  _sectionTitle("下载性能"),
                  Container(
                    decoration: BoxDecoration(
                      color: cardBg(context),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: cardBorder(context)),
                    ),
                    child: Column(
                      children: [
                        ListTile(
                          leading: const Icon(Icons.queue),
                          title: const Text("最大同时下载数"),
                          subtitle: const Text("最高 10 个任务"),
                          trailing: DropdownButton<int>(
                            value: _loading ? null : _maxConcurrent,
                            underline: const SizedBox(),
                            items: List.generate(10, (i) => i + 1)
                                .map(
                                  (v) => DropdownMenuItem(
                                      value: v, child: Text("$v")),
                                )
                                .toList(),
                            onChanged: _loading ? null : (v) {
                              if (v != null) _changeMaxConcurrent(v);
                            },
                          ),
                        ),
                        Divider(height: 1, color: cardBorder(context)),
                        ListTile(
                          leading: const Icon(Icons.speed),
                          title: const Text("全局下载限速"),
                          subtitle: const Text("游戏与补丁任务共享，留空或 0 不限速"),
                          trailing: SizedBox(
                            width: 132,
                            child: TextField(
                              controller: _speedCtrl,
                              enabled: !_loading,
                              textAlign: TextAlign.end,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                suffixText: "KB/s",
                                isDense: true,
                              ),
                              onSubmitted: (_) => _saveSpeedLimit(),
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: FilledButton(
                              onPressed: _loading ? null : _saveSpeedLimit,
                              child: const Text("保存限速"),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_loading) const PagePending(label: '正在读取下载设置'),
                ],
              ),
      );

  Widget _sectionTitle(String t) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(
          t,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
      );
}
