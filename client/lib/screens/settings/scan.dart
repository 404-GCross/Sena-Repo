part of '../settings_screen.dart';

class _ScanSettingsPage extends StatefulWidget {
  final ApiClient api;
  const _ScanSettingsPage({required this.api});
  @override
  State<_ScanSettingsPage> createState() => _ScanSettingsPageState();
}

class _ScanSettingsPageState extends State<_ScanSettingsPage> {
  static const _defaultScraperOrder = [
    "hikarinagi",
    "vndb_kana",
    "bangumi",
    "steam",
    "nextmoe",
  ];
  static const _scraperLabels = {
    "vndb_kana": "VNDB",
    "bangumi": "Bangumi",
    "steam": "Steam",
    "hikarinagi": "Hikarinagi",
    "nextmoe": "NextMoe",
  };
  static const _hikarinagiScopes = ["catalog:full", "catalog:read"];
  List<String> _scraperOrder = List<String>.from(_defaultScraperOrder);
  List<Map<String, dynamic>> _roots = [];
  List<Map<String, dynamic>> _patchRoots = [];
  List<Map<String, dynamic>> _fileSources = [];
  bool _rootsPending = true;
  bool _patchRootsPending = true;
  bool _sourcesPending = true;
  bool _optionsPending = true;
  bool _scrapersPending = true;
  int _scanDepth = 2;
  bool _autoScan = false;
  int _interval = 24;
  bool _loading = false;
  Map<String, dynamic>? _scanStatus;
  Timer? _scanStatusTimer;
  bool _scanStatusRequestInFlight = false;
  bool _agentScanActive = false;
  int _agentProgressRevision = 0;
  Map<String, dynamic>? _scrapeJob;
  bool _scraping = false;
  int? _polledJobId;
  DateTime? _lastScrapeLookup;
  bool _scrapeAfterScan = false;
  String? _chainScanId;
  (int, int)? _chainScope;
  bool _testingHikarinagi = false;
  bool _testingNextMoe = false;
  final Set<int> _testingOpenListSources = {};
  // Scraper sources
  final _sources = {
    "vndb_kana": true,
    "bangumi": true,
    "steam": true,
    "hikarinagi": true,
    "nextmoe": false,
  };
  final _keys = {
    "vndb_token": TextEditingController(),
    "hikarinagi_client_id": TextEditingController(),
    "hikarinagi_client_secret": TextEditingController(),
    "hikarinagi_scope": TextEditingController(text: "catalog:full"),
    "nextmoe_api_key": TextEditingController(),
    "proxy": TextEditingController(),
  };

  Timer? _scraperSaveTimer;
  Future<bool> _scraperWrite = Future.value(true);
  late final (int, int) _settingsScope;


  String _scraperMode = "classic";
  String _patchNameSource = "nextmoe";
  bool _hikarinagiCredsOpen = false;
  bool _nextmoeCredsOpen = false;

  void _update(VoidCallback change) {
    if (mounted) setState(change);
  }

  @override
  void initState() {
    super.initState();
    _settingsScope = widget.api.sessionScope;
    _loadRoots().whenComplete(() {
      if (mounted) setState(() => _rootsPending = false);
    });
    _loadPatchRoots().whenComplete(() {
      if (mounted) setState(() => _patchRootsPending = false);
    });
    _loadFileSources().whenComplete(() {
      if (mounted) setState(() => _sourcesPending = false);
    });
    _loadScanSettings().whenComplete(() {
      if (mounted) setState(() => _optionsPending = false);
    });
    _loadScraperSettings().whenComplete(() {
      if (mounted) setState(() => _scrapersPending = false);
    });
    _startScanStatusPolling();
  }

  Future<void> _loadScanSettings() async {
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/settings/scan"),
        headers: widget.api.headers,
      );
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body);
        if (mounted) {
          setState(() {
            _autoScan = data["auto_scan"] ?? false;
            _interval = data["scan_interval"] ?? 24;
            _scanDepth = _coerceScanDepth(
              data["scan_depth"],
              data["scan_structure"],
            );
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _saveScanSettings() async {
    try {
      final resp = await http.put(
        Uri.parse("${widget.api.baseUrl}/api/settings/scan"),
        headers: {"Content-Type": "application/json", ...widget.api.headers},
        body: jsonEncode({
          "auto_scan": _autoScan,
          "scan_interval": _interval,
          "scan_structure": _structureFromDepth(_scanDepth),
          "scan_depth": _scanDepth,
        }),
      );
      if (resp.statusCode != 200) {
        if (mounted) _toast(context, "保存扫描设置失败 (${resp.statusCode})");
      }
    } catch (e) {
      if (mounted) _toast(context, "保存扫描设置失败: $e");
    }
  }

  int _coerceScanDepth(dynamic value, dynamic structure) {
    final parsed = value is int ? value : int.tryParse(value?.toString() ?? "");
    return (parsed ?? _depthFromStructure(structure)).clamp(0, 8).toInt();
  }

  int _depthFromStructure(dynamic value) {
    return switch (value?.toString()) {
      "flat" => 0,
      "game_only" => 1,
      _ => 2,
    };
  }

  String _structureFromDepth(int depth) {
    if (depth <= 0) return "flat";
    if (depth == 1) return "game_only";
    return "company_game";
  }

  String _scanDepthLabel(int depth) {
    if (depth <= 0) return "根目录 -> 压缩包";
    if (depth == 1) return "根目录 -> 游戏 -> 压缩包";
    if (depth == 2) return "根目录 -> 会社 -> 游戏 -> 压缩包";
    if (depth == 3) return "根目录 -> 分类 -> 会社 -> 游戏 -> 压缩包";
    return "根目录 -> ... -> 分类 -> 会社 -> 游戏 -> 压缩包";
  }

  String _responseMessage(http.Response resp) {
    try {
      final data = jsonDecode(resp.body);
      if (data is Map && data["detail"] != null) {
        return data["detail"].toString();
      }
      if (data is Map && data["message"] != null) {
        return data["message"].toString();
      }
    } catch (_) {}
    return resp.body.isNotEmpty ? resp.body : "HTTP ${resp.statusCode}";
  }

  Future<void> _scanAndScrapeNow() async {
    if (_loading) return;
    final scope = widget.api.sessionScope;
    setState(() => _loading = true);
    try {
      final mode = await chooseScanMode(context, widget.api, 'game');
      if (mode == null || !mounted || scope != widget.api.sessionScope) return;
      if (mode == 'agent') {
        await _startAgentScan();
        return;
      }
      if (!await _flushScraperSave() || !mounted || scope != widget.api.sessionScope) return;
      final sources = await readScraperSources(context, widget.api);
      if (sources == null || !mounted || scope != widget.api.sessionScope) return;
      if (sources.enabled.isEmpty) {
        _toast(context, "请先启用至少一个刮削源");
        return;
      }
      setState(() => _scrapeJob = null);
      final result = await widget.api.refreshAllRoots(scrape: true);
      await _loadRoots();
      if (!mounted || scope != widget.api.sessionScope) return;
      if (result['scrape_job_id'] case final int jobId) {
        _watchScrape(jobId);
      } else {
        // Older servers only support a client-triggered follow-up.
        _chainScanId = result['run_id'] as String?;
        _chainScope = scope;
        _scrapeAfterScan = _chainScanId != null;
      }
      _startScanStatusPolling();
      if (mounted) _toast(context, "扫描已触发，完成后会自动刮削");
    } catch (e) {
      _scrapeAfterScan = false;
      if (mounted) _toast(context, "扫描启动失败: $e");
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _clearAndRescan() async {
    String? mode;
    try {
      mode = await chooseScanMode(context, widget.api, 'game');
    } catch (e) {
      if (mounted) await showFeedbackDialog(context, '$e', error: true);
      return;
    }
    if (mode == null || !mounted) return;
    final confirmed = await confirmDestructiveAction(context, section: '游戏库　/　扫描',
        title: mode == 'agent' ? "清空并使用智能体重扫？" : "清空游戏库并重新扫描？",
        action: '清空并重扫', message:
          "将清理可重建的扫描条目、版本、分类关联和刮削数据，保留手动条目、名称锁定和元数据锁定条目。\n\n"
          "不会删除本地或网盘文件、游戏库目录设置和 Steam 补丁库设置。清理提交后，停止任务只会停止重建，不会撤销清理。\n\n"
          "本次方式：${mode == 'agent' ? '智能体优先，常规扫描兜底' : '常规扫描'}。",
    );
    if (confirmed != true || !mounted) return;

    try {
      if (mode == 'agent') {
        await _startAgentScan(clearExisting: true);
        return;
      }
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/roots/clear-and-refresh"),
        headers: widget.api.headers,
      );
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw Exception(_responseMessage(resp));
      }
      if ((jsonDecode(resp.body) as Map)['status'] == 'cancelled') {
        if (mounted) await showFeedbackDialog(context, '扫描已停止，未提交清理');
        return;
      }
      await _loadRoots();
      _startScanStatusPolling();
      if (mounted) _toast(context, "常规重扫已排队，验证所有根目录后才会重建条目");
    } catch (e) {
      if (!mounted) return;
      await showFeedbackDialog(context, '$e', error: true);
    }
  }

  Future<void> _startAgentScan({bool clearExisting = false}) async {
    setState(() => _loading = true);
    try {
      await AgentService(widget.api).request('POST', '/jobs', {
        'kind': 'game',
        if (clearExisting) 'clear_existing': true,
      });
      if (!mounted) return;
      setState(() {
        _scrapeAfterScan = false;
        _agentScanActive = true;
        _agentProgressRevision++;
      });
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _startScanStatusPolling() {
    _scanStatusTimer?.cancel();
    unawaited(_loadScanStatus());
    _scanStatusTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _loadScanStatus(),
    );
  }

  Future<void> _loadScanStatus() async {
    if (_scanStatusRequestInFlight || !mounted) return;
    _scanStatusRequestInFlight = true;
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/roots/scan-status"),
        headers: widget.api.headers,
      );
      if (resp.statusCode != 200 || !mounted) {
        if (resp.statusCode >= 400 && mounted) {
          _scanStatusTimer?.cancel();
          _scanStatusTimer = null;
        }
        return;
      }
      final status = jsonDecode(resp.body) as Map<String, dynamic>;
      setState(() => _scanStatus = status);
      final state = status["status"]?.toString();
      final lastLookup = _lastScrapeLookup;
      if (!_scraping && _polledJobId == null && (lastLookup == null || DateTime.now().difference(lastLookup).inSeconds >= 10)) {
        _lastScrapeLookup = DateTime.now();
        unawaited(_checkActiveJob());
      }
      if (!taskActive(state)) {
        final wasWaitingForScrape = _scrapeAfterScan;
        final shouldScrape = wasWaitingForScrape && _chainScope == widget.api.sessionScope && state == "completed" && _chainScanId == status['run_id'];
        _scrapeAfterScan = false;
        if (shouldScrape) {
          unawaited(_startBatchScrape(afterScan: _chainScanId));
        } else if (wasWaitingForScrape && state == "failed" && mounted) {
          _toast(context, "扫描失败，已停止自动刮削");
        }
      }
    } catch (_) {
      // The settings page can still be used when an older server lacks this endpoint.
    } finally {
      _scanStatusRequestInFlight = false;
    }
  }

  Future<void> _checkActiveJob() async {
    final scope = widget.api.sessionScope;
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/scrape/jobs"),
        headers: widget.api.headers,
      );
      if (resp.statusCode == 200 && mounted && scope == widget.api.sessionScope && _polledJobId == null) {
        final jobs =
            (jsonDecode(resp.body) as List).cast<Map<String, dynamic>>();
        final running = jobs.cast<Map<String, dynamic>?>().firstWhere(
              (j) => taskActive(j?['status']),
              orElse: () => null,
            );
        if (running != null) {
          setState(() {
            _scrapeJob = running;
            _scraping = true;
          });
          _pollJob(running["id"] as int);
        } else if (jobs.isNotEmpty && jobs.first['id'] != _scrapeJob?['id']) {
          _pollJob(jobs.first['id'] as int);
        }
      }
    } catch (_) {}
  }

  Future<void> _startBatchScrape({String? afterScan}) async {
    setState(() => _scraping = true);
    try {
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/scrape/batch"),
        headers: {"Content-Type": "application/json", ...widget.api.headers},
        body: jsonEncode({
          "mode": "missing",
          if (afterScan != null) 'after_scan_id': afterScan,
        }),
      );
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        final jobId = data["job_id"] as int;
        final skipped = (data["skipped_locked"] as num?)?.toInt() ?? 0;
        if (mounted) {
          _toast(
            context,
            skipped > 0
                ? "扫描完成，已开始批量刮削（跳过 $skipped 个已锁定条目）"
                : "扫描完成，已开始批量刮削",
          );
        }
        if (mounted) _pollJob(jobId);
      } else {
        if (mounted) _toast(context, "刮削启动失败: ${_responseMessage(resp)}");
        if (mounted) setState(() => _scraping = false);
      }
    } catch (e) {
      if (mounted) _toast(context, "刮削启动失败: $e");
      if (mounted) setState(() => _scraping = false);
    }
  }

  void _watchScrape(int id) {
    if (!mounted) return;
    setState(() {
      _scrapeJob = {'id': id, 'status': 'pending'};
      _scraping = true;
    });
    unawaited(_pollJob(id));
  }

  Future<void> _pollJob(int jobId) async {
    if (_polledJobId == jobId) return;
    _polledJobId = jobId;
    final scope = widget.api.sessionScope;
    while (mounted && _polledJobId == jobId && scope == widget.api.sessionScope) {
      try {
        final resp = await http.get(
          Uri.parse("${widget.api.baseUrl}/api/scrape/jobs/$jobId"),
          headers: widget.api.headers,
        );
        if (!mounted || scope != widget.api.sessionScope || _polledJobId != jobId) return;
        if ([401, 403, 404].contains(resp.statusCode)) {
          setState(() { _scrapeJob = null; _scraping = false; _polledJobId = null; });
          return;
        }
        if (resp.statusCode == 200) {
          final job = jsonDecode(resp.body) as Map<String, dynamic>;
          if (_polledJobId != jobId) return;
          if (mounted) setState(() => _scrapeJob = job);
          if (!taskActive(job['status'])) {
            _polledJobId = null;
            if (mounted) setState(() => _scraping = false);
            return;
          }
        }
      } catch (_) {}
      await Future.delayed(const Duration(seconds: 2));
    }
  }

  @override
  Widget build(BuildContext context) => AppScaffold(
        title: "扫描设置",
        subtitle: "配置游戏库、补丁库、OpenList 和刮削来源",
        leading: const Icon(Icons.manage_search_outlined, size: 24),
        scrollable: false,
        padding: EdgeInsets.zero,
        child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  _openListSourceSection(),
                  _directorySection(
                    title: "\u6e38\u620f\u5e93\u76ee\u5f55",
                    items: _roots,
                    onAdd: () => _saveDirectory(patchRoot: false),
                    onEdit: (item) => _saveDirectory(initial: item, patchRoot: false),
                    onDelete: (id) => _deleteRoot(id, patch: false),
                  ),
                  _directorySection(
                    title: "Steam \u8865\u4e01\u5e93\u76ee\u5f55",
                    items: _patchRoots,
                    description:
                        "添加补丁目录时选择“服务端本地补丁库”或“OpenList 补丁库”；OpenList 再选择本地映射或网盘，网盘模式不会下载远程压缩包探测目录树。",
                    onAdd: () => _saveDirectory(patchRoot: true),
                    onEdit: (item) => _saveDirectory(initial: item, patchRoot: true),
                    onDelete: (id) => _deleteRoot(id, patch: true),
                    patchRoot: true,
                  ),
                  // ── Actions ──
                  _sectionHeader("操作", Icons.play_arrow_outlined),
                  const SizedBox(height: 8),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final narrow = constraints.maxWidth < 620;
                      final width = narrow
                          ? constraints.maxWidth
                          : (constraints.maxWidth - 12) / 2;
                      final scanActive = taskActive(_scanStatus?['status']);
                      final scrapeStatus = _scrapeJob?["status"]?.toString();
                      final scrapeActive = _scraping || taskActive(scrapeStatus);
                      final actionActive = _loading || scanActive || scrapeActive || _agentScanActive;
                      final pending = _rootsPending || _sourcesPending || _optionsPending || _scrapersPending;
                      final actionLabel = _agentScanActive ? "智能体扫描中..." : scanActive
                          ? "扫描中..."
                          : (scrapeActive ? "刮削中..." : _loading ? "正在读取…" : "扫描并刮削");
                      return Wrap(
                        spacing: 12,
                        runSpacing: 12,
                        children: [
                          SizedBox(
                            width: width,
                            child: FilledButton.tonalIcon(
                              onPressed: !actionActive && !pending
                                  ? _scanAndScrapeNow
                                  : null,
                              icon: actionActive
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.sync, size: 18),
                              label: Text(actionLabel),
                              style: FilledButton.styleFrom(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 14),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ),
                          SizedBox(
                            width: width,
                            child: OutlinedButton.icon(
                              onPressed: actionActive || pending ? null : _clearAndRescan,
                              icon: const Icon(Icons.delete_sweep, size: 18),
                              label: const Text("清空并重扫"),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.red,
                                side: const BorderSide(color: Colors.red),
                                padding:
                                    const EdgeInsets.symmetric(vertical: 14),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),

                  // ── Scan progress ──
                  const SizedBox(height: 20),
                  Row(children: [
                    Expanded(child: _sectionHeader("扫描进度", Icons.sync)),
                    TextButton.icon(
                      onPressed: () => Navigator.push(context, MaterialPageRoute(
                        builder: (_) => AgentJobsScreen(api: widget.api),
                      )),
                      icon: const Icon(Icons.history, size: 16),
                      label: const Text("智能体历史"),
                    ),
                  ]),
                  const SizedBox(height: 8),
                  AgentScanProgress(
                    key: ValueKey(_agentProgressRevision),
                    api: widget.api,
                    showCompleted: !taskActive(_scanStatus?['status']),
                    onActivityChanged: (active) {
                      if (mounted && active != _agentScanActive) {
                        setState(() => _agentScanActive = active);
                      }
                    },
                  ),
                  if (!_agentScanActive && _scanStatus != null &&
                      (taskActive(_scanStatus!['status']) || _scanStatus!['status']=='cancelled' ||
                          _scanStatus!["status"] == "completed" ||
                          _scanStatus!["status"] == "failed")) ...[
                    _buildScanStatusCard(),
                  ],

                  // ── Scrape job progress ──
                  if (_scrapeJob != null) ...[
                    const SizedBox(height: 20),
                    _sectionHeader("刮削任务", Icons.cloud_sync),
                    const SizedBox(height: 8),
                    _buildScrapeJobStatusCard(),
                  ],

                  const SizedBox(height: 24),

                  // ── Options ──
                  _sectionHeader("选项", Icons.tune),
                  const SizedBox(height: 8),
                  if (_optionsPending)
                    const PagePending(label: '正在读取扫描选项')
                  else
                  AppTileGroup(
                    child: Column(
                      children: [
                        ListTile(
                          title: const Text("游戏目录层级",
                              style: TextStyle(fontSize: 14)),
                          subtitle: Text(
                            _scanDepthLabel(_scanDepth),
                            style: AppText.bodySmall.copyWith(
                              color: hintColor(context),
                            ),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: "减少层级",
                                icon: const Icon(Icons.remove_circle_outline),
                                onPressed: _scanDepth <= 0
                                    ? null
                                    : () {
                                        setState(() => _scanDepth--);
                                        _saveScanSettings();
                                      },
                              ),
                              SizedBox(
                                width: 28,
                                child: Text(
                                  "$_scanDepth",
                                  textAlign: TextAlign.center,
                                  style: AppText.bodyMedium.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: "增加层级",
                                icon: const Icon(Icons.add_circle_outline),
                                onPressed: _scanDepth >= 8
                                    ? null
                                    : () {
                                        setState(() => _scanDepth++);
                                        _saveScanSettings();
                                      },
                              ),
                            ],
                          ),
                        ),
                        _divider(),
                        SwitchListTile(
                          title: const Text("自动扫描",
                              style: TextStyle(fontSize: 14)),
                          subtitle: Text(
                            _autoScan ? "每 $_interval 小时" : "关闭",
                            style: AppText.bodySmall.copyWith(
                              color: hintColor(context),
                            ),
                          ),
                          value: _autoScan,
                          onChanged: (v) {
                            setState(() => _autoScan = v);
                            _saveScanSettings();
                          },
                          dense: true,
                        ),
                        if (_autoScan) ...[
                          _divider(),
                          ListTile(
                            title: const Text(
                              "扫描间隔（小时）",
                              style: TextStyle(fontSize: 14),
                            ),
                            trailing: SizedBox(
                              width: 80,
                              child: TextField(
                                keyboardType: TextInputType.number,
                                decoration: InputDecoration(
                                  isDense: true,
                                  hintText: "$_interval",
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 8,
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                ),
                                onChanged: (v) {
                                  final n = int.tryParse(v);
                                  if (n != null && n > 0) {
                                    setState(() => _interval = n);
                                  }
                                },
                                onSubmitted: (_) => _saveScanSettings(),
                                onEditingComplete: _saveScanSettings,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),

                  // ── Scraper sources ──
                  const SizedBox(height: 24),
                  _sectionHeader("刮削源", Icons.image_search),
                  const SizedBox(height: 8),
                  if (_scrapersPending)
                    const PagePending(label: '正在读取刮削源')
                  else ...[
                  ScraperModePicker(_scraperMode, (mode) {
                    setState(() => _scraperMode = mode);
                    _scheduleScraperSave(immediate: true);
                  }),
                  const SizedBox(height: 10),
                  if (_scraperMode == "nextmoe")
                    _nextmoeSourceCard()
                  else
                    _classicScraperList(),
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: cardBg(context),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: cardBorder(context)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          "HTTP 代理",
                          style: AppText.bodySmall.copyWith(
                            fontWeight: FontWeight.w600,
                            color: subTextColor(context),
                          ),
                        ),
                        Text(
                          "刮削源通过代理访问，如日本代理",
                          style:
                              AppText.label.copyWith(color: Colors.grey[600]),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _keys["proxy"],
                                decoration: InputDecoration(
                                  hintText: "http://127.0.0.1:7890",
                                  isDense: true,
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 10,
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            OutlinedButton(
                              onPressed: _testProxy,
                              style: OutlinedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 12,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                              child: const Text("测试"),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerRight,
                          child: FilledButton.icon(
                            onPressed: _saveProxy,
                            icon: const Icon(Icons.save_outlined, size: 17),
                            label: const Text("保存代理"),
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  ],
                ],
              ),
      );

  Widget _sectionHeader(String title, IconData icon) => Row(
        children: [
          Icon(icon, size: 18, color: sectionIconColor(context)),
          const SizedBox(width: 6),
          Text(
            title,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: sectionTextColor(context),
            ),
          ),
        ],
      );

  Widget _hintCard(String text) => Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: cardBg(context),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: cardBorder(context)),
        ),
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

  Widget _divider() =>
      Divider(height: 1, thickness: 0.5, color: cardBorder(context));

  @override
  void dispose() {
    unawaited(_flushScraperSave());
    _scanStatusTimer?.cancel();
    for (final c in _keys.values) {
      c.dispose();
    }
    super.dispose();
  }
}
