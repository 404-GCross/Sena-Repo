import 'package:flutter/material.dart';
import '../utils/theme_utils.dart';
import 'app_shell.dart';

class SourceDirectoryDialog extends StatefulWidget {
  final List<Map<String, dynamic>> fileSources;
  final String purposeLabel;
  final bool patchRoot;
  final Map<String, dynamic>? initial;
  final bool setup;
  const SourceDirectoryDialog({
    super.key,
    this.setup = false,
    required this.fileSources,
    required this.purposeLabel,
    this.patchRoot = false,
    this.initial,
  });

  @override
  State<SourceDirectoryDialog> createState() => _SourceDirectoryDialogState();
}

class _SourceDirectoryDialogState extends State<SourceDirectoryDialog> {
  String _sourceType = "local";
  int? _sourceId;
  String _analysisMode = "auto";
  final _pathCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    if (initial != null) {
      _sourceType = initial["source_type"]?.toString() == "openlist" ? "openlist" : "local";
      if (widget.setup) {
        final index = widget.fileSources.indexWhere(
          (s) => s['base_url'] == initial['base_url'] && s['username'] == initial['username'],
        );
        _sourceId = index < 0 ? null : index;
      } else {
        _sourceId = initial['source_id'] as int?;
      }
      final initialMode = initial["analysis_mode"]?.toString();
      _analysisMode = initialMode == "manual" || (initialMode == null && _sourceType == "openlist")
          ? "manual"
          : "auto";
      _pathCtrl.text = (initial["source_path"] ?? initial["path"] ?? "").toString();
    }
  }

  @override
  void dispose() {
    _pathCtrl.dispose();
    super.dispose();
  }

  Widget _analysisModeCard({required String title, required List<Widget> children}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: AppText.bodySmall.copyWith(color: Colors.grey)),
        const SizedBox(height: 8),
        RadioGroup<String>(
          groupValue: _analysisMode,
          onChanged: (value) => setState(() => _analysisMode = value ?? _analysisMode),
          child: AppTileGroup(child: Column(children: children)),
        ),
      ],
    );
  }

  Widget _localPatchAnalysisSelector() {
    return _analysisModeCard(
      title: "补丁规则模式",
      children: [
        RadioListTile<String>(
          value: "auto",
          dense: true,
          title: const Text("自动分析压缩包"),
          subtitle: Text(
            "适合服务端本地目录，可读取目录树并推荐规则。",
            style: AppText.bodySmall.copyWith(color: Colors.grey),
          ),
        ),
        RadioListTile<String>(
          value: "manual",
          dense: true,
          title: const Text("手动配置规则"),
          subtitle: Text(
            "不扫描压缩包目录树，按补丁说明手写注入规则。",
            style: AppText.bodySmall.copyWith(color: Colors.grey),
          ),
        ),
      ],
    );
  }

  Widget _openListPatchStorageSelector() {
    return _analysisModeCard(
      title: "OpenList 存储类型",
      children: [
        RadioListTile<String>(
          value: "auto",
          dense: true,
          title: const Text("本地映射"),
          subtitle: Text(
            "OpenList 挂载的是服务端本地磁盘，可以读取压缩包目录树并自动推荐规则。",
            style: AppText.bodySmall.copyWith(color: Colors.grey),
          ),
        ),
        RadioListTile<String>(
          value: "manual",
          dense: true,
          title: const Text("网盘"),
          subtitle: Text(
            "OpenList 挂载的是云盘或远程存储，不下载整包探测目录，只手写注入规则。",
            style: AppText.bodySmall.copyWith(color: Colors.grey),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final openListSources = widget.setup
        ? [
            for (final entry in widget.fileSources.asMap().entries)
              {
                'id': entry.key,
                'name': entry.value['source_name'],
                'base_url': entry.value['base_url'],
              },
          ]
        : widget.fileSources.where((s) => s["type"] == "openlist").toList();
    final selectedSourceId = openListSources.any((s) => s["id"] == _sourceId) ? _sourceId : null;
    final localLabel = widget.patchRoot ? "服务端本地补丁库" : "\u672c\u5730\u6587\u4ef6\u6e90";
    final openListLabel = widget.patchRoot ? "OpenList 补丁库" : "OpenList";
    return AlertDialog(
      title: Text(
        "${widget.initial == null ? "\u6dfb\u52a0" : "\u7f16\u8f91"}${widget.purposeLabel}\u76ee\u5f55",
      ),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: SegmentedButton<String>(
                  segments: [
                    ButtonSegment(
                      value: "local",
                      label: Text(localLabel),
                      icon: const Icon(Icons.folder_outlined),
                    ),
                    ButtonSegment(
                      value: "openlist",
                      label: Text(openListLabel),
                      icon: const Icon(Icons.cloud_outlined),
                    ),
                  ],
                  selected: {_sourceType},
                  onSelectionChanged: (v) => setState(() {
                    _sourceType = v.first;
                    if (widget.patchRoot) {
                      _analysisMode = _sourceType == "openlist" ? "manual" : "auto";
                    }
                    if (_sourceType == "openlist" &&
                        _sourceId == null &&
                        openListSources.isNotEmpty) {
                      _sourceId = openListSources.first["id"] as int;
                    }
                  }),
                ),
              ),
              const SizedBox(height: 20),
              if (_sourceType == "openlist") ...[
                if (openListSources.isEmpty)
                  Text(
                    "\u8bf7\u5148\u6dfb\u52a0 OpenList \u670d\u52a1\u5668",
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  )
                else
                  DropdownButtonFormField<int>(
                    initialValue: selectedSourceId,
                    decoration: const InputDecoration(labelText: "OpenList \u670d\u52a1\u5668"),
                    items: openListSources
                        .map(
                          (s) => DropdownMenuItem<int>(
                            value: s["id"] as int,
                            child: Text((s["name"] ?? s["base_url"] ?? "OpenList").toString()),
                          ),
                        )
                        .toList(),
                    onChanged: (v) => setState(() => _sourceId = v),
                  ),
                const SizedBox(height: 12),
              ],
              TextField(
                controller: _pathCtrl,
                decoration: InputDecoration(
                  labelText: _sourceType == "openlist"
                      ? (widget.patchRoot ? "OpenList 补丁目录" : "\u8fdc\u7a0b\u76ee\u5f55")
                      : (widget.patchRoot
                            ? "服务端本地补丁目录"
                            : "\u670d\u52a1\u7aef\u672c\u5730\u76ee\u5f55"),
                  hintText: _sourceType == "openlist"
                      ? (widget.patchRoot ? "/Patches" : "/Games")
                      : (widget.patchRoot ? "/steam_patch" : "/data/games"),
                ),
              ),
              if (widget.patchRoot && (!widget.setup || _sourceType == "openlist")) ...[
                const SizedBox(height: 16),
                if (_sourceType == "openlist")
                  _openListPatchStorageSelector()
                else
                  _localPatchAnalysisSelector(),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text("\u53d6\u6d88")),
        FilledButton(
          onPressed: () {
            final path = _pathCtrl.text.trim();
            if (path.isEmpty) return;
            final payload = <String, dynamic>{"source_type": _sourceType, "path": path};
            if (!widget.patchRoot && widget.initial != null) {
              payload['enable_batch_scrape'] = widget.initial!['enable_batch_scrape'] ?? true;
            }
            if (widget.patchRoot) {
              payload["analysis_mode"] = _analysisMode;
            }
            if (_sourceType == "openlist") {
              if (selectedSourceId == null) return;
              if (widget.setup) {
                final source = widget.fileSources[selectedSourceId];
                for (final key in ['source_name', 'base_url', 'username', 'password']) {
                  payload[key] = source[key];
                }
              } else {
                payload['source_id'] = selectedSourceId;
              }
            }
            Navigator.pop(context, payload);
          },
          child: const Text("\u4fdd\u5b58"),
        ),
      ],
    );
  }
}

class OpenListSourceDialog extends StatefulWidget {
  final Map<String, dynamic>? initial;
  final bool setup;
  const OpenListSourceDialog({super.key, this.initial, this.setup = false});

  @override
  State<OpenListSourceDialog> createState() => _OpenListSourceDialogState();
}

class _OpenListSourceDialogState extends State<OpenListSourceDialog> {
  final _nameCtrl = TextEditingController(text: "OpenList");
  final _baseUrlCtrl = TextEditingController();
  final _usernameCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    if (initial != null) {
      if (widget.setup) _passwordCtrl.text = initial["password"]?.toString() ?? "";
      _nameCtrl.text = initial[widget.setup ? "source_name" : "name"]?.toString() ?? "OpenList";
      _baseUrlCtrl.text = initial["base_url"]?.toString() ?? "";
      _usernameCtrl.text = initial["username"]?.toString() ?? "";
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _baseUrlCtrl.dispose();
    _usernameCtrl.dispose();
    _passwordCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        widget.initial == null
            ? "\u6dfb\u52a0 OpenList \u670d\u52a1\u5668"
            : "\u7f16\u8f91 OpenList \u670d\u52a1\u5668",
      ),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _nameCtrl,
                decoration: const InputDecoration(labelText: "\u540d\u79f0"),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _baseUrlCtrl,
                decoration: const InputDecoration(labelText: "OpenList \u5730\u5740"),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _usernameCtrl,
                decoration: const InputDecoration(labelText: "用户名（留空则使用访客模式）"),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _passwordCtrl,
                decoration: InputDecoration(
                  labelText: widget.setup || widget.initial == null ? "密码" : "密码（留空则保持不变）",
                ),
                obscureText: true,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text("\u53d6\u6d88")),
        FilledButton(
          onPressed: () {
            final name = _nameCtrl.text.trim();
            final baseUrl = _baseUrlCtrl.text.trim();
            final username = _usernameCtrl.text.trim();
            if (baseUrl.isEmpty) return;
            final payload = <String, dynamic>{
              (widget.setup ? "source_name" : "name"): name.isEmpty ? "OpenList" : name,
              if (!widget.setup) "type": "openlist",
              "base_url": baseUrl,
              "username": username,
            };
            if (widget.setup || widget.initial == null || _passwordCtrl.text.isNotEmpty) {
              payload["password"] = _passwordCtrl.text;
            }
            Navigator.pop(context, payload);
          },
          child: const Text("\u4fdd\u5b58"),
        ),
      ],
    );
  }
}
