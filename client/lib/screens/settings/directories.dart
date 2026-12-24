part of '../settings_screen.dart';

extension _Directories on _ScanSettingsPageState {
  Future<void> _loadRoots() => _loadList('roots', (list) => _roots = list);
  Future<void> _loadPatchRoots() => _loadList('steam/patch-roots', (list) => _patchRoots = list);
  Future<void> _loadFileSources() => _loadList('file-sources', (list) => _fileSources = list);

  Future<void> _loadList(String endpoint, ValueChanged<List<Map<String, dynamic>>> assign) async {
    if (!mounted) return;
    final scope = widget.api.sessionScope;
    try {
      final resp = await http.get(
        Uri.parse('${widget.api.baseUrl}/api/$endpoint'),
        headers: widget.api.headers,
      );
      checkResponse(resp, fallbackMessage: '读取目录设置失败');
      if (!mounted || scope != widget.api.sessionScope) return;
      final list = (jsonDecode(resp.body) as List).cast<Map<String, dynamic>>();
      _update(() => assign(list));
    } catch (error) {
      LoggerService().warn('目录设置读取失败 endpoint=$endpoint reason=${error.runtimeType}');
    }
  }

  Future<void> _saveOpenListSource({Map<String, dynamic>? initial}) =>
      _saveSource('file-sources', OpenListSourceDialog(initial: initial), initial);

  Future<void> _saveDirectory({required bool patchRoot, Map<String, dynamic>? initial}) =>
      _saveSource(
        patchRoot ? 'steam/patch-roots' : 'roots',
        SourceDirectoryDialog(
          fileSources: _fileSources,
          purposeLabel: patchRoot ? 'Steam 补丁库' : '游戏库',
          patchRoot: patchRoot,
          initial: initial,
        ),
        initial,
      );

  Future<void> _saveSource(String endpoint, Widget dialog, Map<String, dynamic>? initial) async {
    final scope = widget.api.sessionScope;
    final payload = await showAppDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => dialog,
    );
    if (payload == null || !mounted || scope != widget.api.sessionScope) return;
    final id = initial?['id'] as int?;
    final label = endpoint == 'file-sources' ? '保存 OpenList 服务器' : (id == null ? '添加目录' : '保存目录');
    final uri = Uri.parse('${widget.api.baseUrl}/api/$endpoint${id == null ? '' : '/$id'}');
    try {
      await LoggerService().action('library', 'source.save', label, () async {
        final send = id == null ? http.post : http.put;
        final resp = await send(
          uri,
          headers: {'Content-Type': 'application/json', ...widget.api.headers},
          body: jsonEncode(payload),
        );
        checkResponse(resp, fallbackMessage: '$label失败');
      }, fields: {'endpoint': endpoint, 'id': id});
      if (!mounted || scope != widget.api.sessionScope) return;
      if (endpoint == 'file-sources' || id == null) await _loadFileSources();
      if (!mounted || scope != widget.api.sessionScope) return;
      if (endpoint == 'roots') await _loadRoots();
      if (endpoint == 'steam/patch-roots') await _loadPatchRoots();
    } catch (error) {
      if (mounted) await showFeedbackDialog(context, '$label失败：$error', error: true);
    }
  }

  Future<void> _testOpenListSource(int sourceId) async {
    if (_testingOpenListSources.contains(sourceId)) return;
    _update(() => _testingOpenListSources.add(sourceId));
    final stopwatch = Stopwatch()..start();
    try {
      final resp = await http
          .post(
            Uri.parse("${widget.api.baseUrl}/api/file-sources/test"),
            headers: {"Content-Type": "application/json", ...widget.api.headers},
            body: jsonEncode({"source_id": sourceId, "path": "/"}),
          )
          .timeout(const Duration(seconds: 25));
      stopwatch.stop();
      if (!mounted) return;
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        _toast(context, "OpenList 连接正常（${stopwatch.elapsedMilliseconds}ms）");
      } else {
        _toast(context, "OpenList 连接失败: ${_responseMessage(resp)}");
      }
    } catch (e) {
      stopwatch.stop();
      if (mounted) _toast(context, "OpenList 连接失败: $e");
    } finally {
      if (mounted) {
        _update(() => _testingOpenListSources.remove(sourceId));
      }
    }
  }

  Future<void> _deleteRoot(int id, {required bool patch}) async {
    final endpoint = patch ? 'steam/patch-roots' : 'roots';
    final scope = widget.api.sessionScope;
    try {
      await LoggerService().action('library', 'root.delete', '删除目录', () async {
        final response = await http.delete(
          Uri.parse('${widget.api.baseUrl}/api/$endpoint/$id'),
          headers: widget.api.headers,
        );
        checkResponse(response, fallbackMessage: '删除目录失败');
      }, fields: {'root_id': id, 'patch': patch});
      if (!mounted || scope != widget.api.sessionScope) return;
      await (patch ? _loadPatchRoots() : _loadRoots());
    } catch (error) {
      if (mounted) await showFeedbackDialog(context, '删除目录失败：$error', error: true);
    }
  }

  Widget _directorySection({
    required String title,
    required List<Map<String, dynamic>> items,
    required VoidCallback onAdd,
    required void Function(Map<String, dynamic> item) onEdit,
    required void Function(int id) onDelete,
    String? description,
    bool patchRoot = false,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _sectionHeader(title, Icons.folder_outlined),
      if (description != null && description.trim().isNotEmpty) ...[
        const SizedBox(height: 4),
        Text(description, style: AppText.bodySmall.copyWith(color: hintColor(context))),
      ],
      const SizedBox(height: 8),
      if (patchRoot ? _patchRootsPending : _rootsPending)
        PagePending(label: '正在读取$title')
      else if (items.isEmpty)
        _hintCard("\u6682\u65e0\u76ee\u5f55")
      else
        ...items.map(
          (r) => Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: cardBg(context),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: cardBorder(context)),
            ),
            child: Row(
              children: [
                Icon(
                  (r["source_type"] == "openlist") ? Icons.cloud_outlined : Icons.folder,
                  size: 20,
                  color: hintColor(context),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        (r["source_type"] == "openlist")
                            ? (patchRoot
                                  ? (r["analysis_mode"] == "auto"
                                        ? "OpenList 本地映射补丁库"
                                        : "OpenList 网盘补丁库")
                                  : "OpenList 游戏库")
                            : (patchRoot ? "服务端本地补丁库" : "\u672c\u5730\u6587\u4ef6\u6e90"),
                        style: AppText.bodySmall.copyWith(color: hintColor(context)),
                      ),
                      Text(
                        (r["source_path"] ?? r["path"] ?? "").toString(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 14),
                      ),
                      if (r.containsKey("analysis_mode"))
                        Text(
                          r["analysis_mode"] == "manual" ? "手动配置规则" : "自动分析压缩包",
                          style: AppText.bodySmall.copyWith(color: hintColor(context)),
                        ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.edit_outlined, size: 20),
                  onPressed: _sourcesPending ? null : () => onEdit(r),
                  tooltip: "\u7f16\u8f91",
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, color: Colors.red, size: 20),
                  onPressed: () => onDelete(r["id"] as int),
                  tooltip: "\u5220\u9664",
                ),
              ],
            ),
          ),
        ),
      Align(
        alignment: Alignment.centerLeft,
        child: FilledButton.icon(
          onPressed: _sourcesPending || (patchRoot ? _patchRootsPending : _rootsPending)
              ? null
              : onAdd,
          icon: const Icon(Icons.add, size: 18),
          label: const Text("\u6dfb\u52a0\u76ee\u5f55"),
        ),
      ),
      const SizedBox(height: 24),
    ],
  );

  Widget _openListSourceSection() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _sectionHeader("OpenList \u670d\u52a1\u5668", Icons.cloud_outlined),
      const SizedBox(height: 8),
      if (_sourcesPending)
        const PagePending(label: '正在读取 OpenList 文件源')
      else if (_fileSources.where((s) => s["type"] == "openlist").isEmpty)
        _hintCard("\u6682\u65e0 OpenList \u670d\u52a1\u5668")
      else
        ..._fileSources.where((s) => s["type"] == "openlist").map((s) {
          final sourceId = s["id"] as int;
          final isTesting = _testingOpenListSources.contains(sourceId);
          return Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: cardBg(context),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: cardBorder(context)),
            ),
            child: Row(
              children: [
                Icon(Icons.cloud_outlined, size: 20, color: hintColor(context)),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        (s["name"] ?? "OpenList").toString(),
                        style: const TextStyle(fontSize: 14),
                      ),
                      Text(
                        (s["base_url"] ?? "").toString(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.bodySmall.copyWith(color: hintColor(context)),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.edit_outlined, size: 20),
                  onPressed: () => _saveOpenListSource(initial: s),
                  tooltip: "\u7f16\u8f91",
                ),
                IconButton(
                  icon: isTesting
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.wifi_tethering_outlined, size: 20),
                  onPressed: isTesting ? null : () => _testOpenListSource(sourceId),
                  tooltip: "测试连接",
                ),
              ],
            ),
          );
        }),
      Align(
        alignment: Alignment.centerLeft,
        child: FilledButton.icon(
          onPressed: _sourcesPending ? null : () => _saveOpenListSource(),
          icon: const Icon(Icons.add, size: 18),
          label: const Text("\u6dfb\u52a0 OpenList \u670d\u52a1\u5668"),
        ),
      ),
      const SizedBox(height: 24),
    ],
  );
}
