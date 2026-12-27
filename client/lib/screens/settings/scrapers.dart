part of '../settings_screen.dart';

extension _Scrapers on _ScanSettingsPageState {
  Widget _hikarinagiCredentialSettings() {
    return Container(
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
            "Hikarinagi 凭据",
            style: AppText.bodySmall.copyWith(
              fontWeight: FontWeight.w600,
              color: subTextColor(context),
            ),
          ),
          Text(
            "使用 Client ID / Secret 获取 catalog API token，密钥保存在服务端配置中",
            style: AppText.label.copyWith(color: Colors.grey[600]),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _keys["hikarinagi_client_id"],
            decoration: InputDecoration(
              labelText: "Client ID",
              isDense: true,
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onChanged: (_) => _scheduleScraperSave(),
            onEditingComplete: () => _scheduleScraperSave(immediate: true),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _keys["hikarinagi_client_secret"],
            obscureText: true,
            decoration: InputDecoration(
              labelText: "Client Secret",
              isDense: true,
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onChanged: (_) => _scheduleScraperSave(),
            onEditingComplete: () => _scheduleScraperSave(immediate: true),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue: _ScanSettingsPageState._hikarinagiScopes.contains(_keys["hikarinagi_scope"]!.text)
                ? _keys["hikarinagi_scope"]!.text
                : "catalog:full",
            decoration: InputDecoration(
              labelText: "Scope",
              helperText: "catalog:full 包含 NSFW 与乙女向条目",
              isDense: true,
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            ),
            items: _ScanSettingsPageState._hikarinagiScopes
                .map(
                  (scope) => DropdownMenuItem<String>(
                    value: scope,
                    child: Text(scope),
                  ),
                )
                .toList(),
            onChanged: (value) {
              if (value != null) {
                _update(() => _keys["hikarinagi_scope"]!.text = value);
                _scheduleScraperSave(immediate: true);
              }
            },
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: _testingHikarinagi ? null : _testHikarinagi,
              icon: _testingHikarinagi
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.wifi_tethering_outlined, size: 17),
              label: const Text("测试连接"),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _loadScraperSettings() async {
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/settings/scraper"),
        headers: widget.api.headers,
      );
      if (!mounted || widget.api.sessionScope != _settingsScope) return;
      checkResponse(resp, fallbackMessage: '读取刮削源配置失败');
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        for (final k in _keys.keys) {
          _keys[k]?.text = data[k]?.toString() ?? "";
        }
        final serverOrder = data["scraper_order"];
        if (serverOrder is List) {
          _scraperOrder = _normalizeScraperOrder(serverOrder);
        }
        final enabled = data["enabled_scrapers"];
        if (enabled is List) {
          final enabledSet = enabled.map((value) => value.toString()).toSet();
          for (final source in _sources.keys) {
            _sources[source] = enabledSet.contains(source);
          }
          _scraperMode =
              enabledSet.contains("nextmoe") ? "nextmoe" : "classic";
        }
        final nameSource = data["nextmoe_patch_name_source"];
        if (nameSource is String && nameSource.isNotEmpty) {
          _patchNameSource = nameSource == "steam" ? "steam" : "nextmoe";
        }
      }
    } catch (error) {
      LoggerService().warn('读取刮削源配置失败 reason=${error.runtimeType}');
    }
  }

  /// Auto-save entry point: immediate for discrete actions (toggles, mode,
  /// ordering), debounced for text fields so typing does not spam the server.
  void _scheduleScraperSave({bool immediate = false}) {
    _scraperSaveTimer?.cancel();
    _scraperSaveTimer = Timer(
      immediate ? Duration.zero : const Duration(milliseconds: 800),
      () => unawaited(_flushScraperSave()),
    );
  }

  /// The proxy is saved explicitly: it takes effect for every scraper, so a
  /// half-typed value must not be pushed by the auto-save debounce.
  Future<void> _saveProxy() async {
    try {
      final resp = await http.put(
        Uri.parse("${widget.api.baseUrl}/api/settings/scraper"),
        headers: {"Content-Type": "application/json", ...widget.api.headers},
        body: jsonEncode({"proxy": _keys["proxy"]!.text.trim()}),
      );
      if (!mounted) return;
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        _toast(context, "代理已保存");
      } else {
        _toast(context, "代理保存失败: ${resp.statusCode}");
      }
    } catch (e) {
      if (mounted) _toast(context, "代理保存失败: $e");
    }
  }

  Future<bool> _flushScraperSave() {
    if (_scraperSaveTimer == null) return _scraperWrite;
    _scraperSaveTimer!.cancel();
    _scraperSaveTimer = null;
    final api = widget.api;
    final body = <String, dynamic>{};
    for (final k in _keys.keys) {
      if (k == 'proxy') continue;
      body[k] = _keys[k]!.text.trim();
    }
    body["scraper_order"] = _scraperOrder;
    body["nextmoe_patch_name_source"] = _patchNameSource;
    body["enabled_scrapers"] = _scraperMode == "nextmoe"
        ? <String>["nextmoe"]
        : _classicScraperOrder
            .where((source) => _sources[source] ?? false)
            .toList();
    final payload = jsonEncode(body);
    return _scraperWrite = _scraperWrite.then((_) async {
      if (_settingsScope != api.sessionScope) return false;
      try {
        final resp = await http.put(
          Uri.parse('${api.baseUrl}/api/settings/scraper'),
          headers: {'Content-Type': 'application/json', ...api.headers},
          body: payload,
        );
        checkResponse(resp, fallbackMessage: '刮削源配置保存失败');
        return true;
      } catch (error) {
        LoggerService().warn('刮削源配置保存失败 reason=${error.runtimeType}');
        if (mounted) await showFeedbackDialog(context, '刮削源配置保存失败: $error', error: true);
        return false;
      }
    });
  }

  Widget _nextmoeCredentialSettings() {
    return Container(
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
            "NextMoe 凭据",
            style: AppText.bodySmall.copyWith(
              fontWeight: FontWeight.w600,
              color: subTextColor(context),
            ),
          ),
          Text(
            "在 developer.nextmoe.dev 自助创建应用并勾选 catalog:read，密钥保存在服务端配置中",
            style: AppText.label.copyWith(color: Colors.grey[600]),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _keys["nextmoe_api_key"],
            obscureText: true,
            onChanged: (_) => _scheduleScraperSave(),
            onEditingComplete: () => _scheduleScraperSave(immediate: true),
            decoration: InputDecoration(
              labelText: "API Key",
              hintText: "nmk_live_...",
              isDense: true,
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: _testingNextMoe ? null : _testNextMoe,
              icon: _testingNextMoe
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.wifi_tethering_outlined, size: 17),
              label: const Text("测试连接"),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _testNextMoe() async {
    _update(() => _testingNextMoe = true);
    try {
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/settings/nextmoe-test"),
        headers: {"Content-Type": "application/json", ...widget.api.headers},
        body: jsonEncode({
          "api_key": _keys["nextmoe_api_key"]!.text.trim(),
        }),
      );
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      if (mounted) {
        _toast(
          context,
          data["ok"] == true
              ? "NextMoe 连接正常（${data["latency_ms"]}ms）"
              : "NextMoe 连接失败: ${data["error"]}",
        );
      }
    } catch (e) {
      if (mounted) _toast(context, "NextMoe 连接失败: $e");
    } finally {
      if (mounted) _update(() => _testingNextMoe = false);
    }
  }

  Future<void> _testHikarinagi() async {
    _update(() => _testingHikarinagi = true);
    try {
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/settings/hikarinagi-test"),
        headers: {"Content-Type": "application/json", ...widget.api.headers},
        body: jsonEncode({
          "client_id": _keys["hikarinagi_client_id"]!.text.trim(),
          "client_secret": _keys["hikarinagi_client_secret"]!.text.trim(),
          "scope": _keys["hikarinagi_scope"]!.text.trim().isEmpty
              ? "catalog:full"
              : _keys["hikarinagi_scope"]!.text.trim(),
        }),
      );
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      if (mounted) {
        _toast(
          context,
          data["ok"] == true
              ? "Hikarinagi 连接正常（${data["latency_ms"]}ms）"
              : "Hikarinagi 连接失败: ${data["error"]}",
        );
      }
    } catch (e) {
      if (mounted) _toast(context, "Hikarinagi 连接失败: $e");
    } finally {
      if (mounted) _update(() => _testingHikarinagi = false);
    }
  }

  Future<void> _testProxy() async {
    try {
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/settings/proxy-test"),
        headers: widget.api.headers,
      );
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      if (mounted) {
        _toast(
          context,
          data["ok"] == true
              ? "连接成功: ${data["latency_ms"]}ms"
              : "连接失败: ${data["error"]}",
        );
      }
    } catch (e) {
      if (mounted) _toast(context, "$e");
    }
  }

  List<String> _normalizeScraperOrder(Iterable values) {
    final result = <String>[];
    for (final value in values) {
      final source = value.toString();
      if (_ScanSettingsPageState._scraperLabels.containsKey(source) && !result.contains(source)) {
        result.add(source);
      }
    }
    for (final source in _ScanSettingsPageState._defaultScraperOrder) {
      if (!result.contains(source)) result.add(source);
    }
    return result;
  }

  Widget _classicScraperList() {
    final sources = _classicScraperOrder;
    return ReorderableListView.builder(
      shrinkWrap: true,
      buildDefaultDragHandles: false,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: sources.length,
      onReorderItem: _reorderClassicSources,
      itemBuilder: (context, index) {
        final source = sources[index];
        final hasCreds = source == "hikarinagi";
        final card = _srcCard(
          key: ValueKey("$source-card"),
          index: index,
          label: _ScanSettingsPageState._scraperLabels[source]!,
          src: source,
          credToggle: hasCreds,
          credsOpen: hasCreds && _hikarinagiCredsOpen,
          onToggleCreds: hasCreds
              ? () =>
                  _update(() => _hikarinagiCredsOpen = !_hikarinagiCredsOpen)
              : null,
        );
        if (!hasCreds) return card;
        // ReorderableListView needs the key on the widget it is handed, so the
        // row plus its inline credentials travel as one keyed block.
        return Column(
          key: ValueKey("$source-block"),
          mainAxisSize: MainAxisSize.min,
          children: [
            card,
            if (_hikarinagiCredsOpen) _hikarinagiCredentialSettings(),
          ],
        );
      },
    );
  }

  Widget _patchNameSourceCard() {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: AppTileGroup(
        child: SwitchListTile(
          title: const Text("补丁名称用 Steam 名称", style: TextStyle(fontSize: 14)),
          subtitle: Text(
            "开启：先刮出 AppID，再用 Steam 商店名称；关闭：直接用 NextMoe 名称",
            style: AppText.bodySmall.copyWith(color: hintColor(context)),
          ),
          value: _patchNameSource == "steam",
          onChanged: (value) {
            _update(() => _patchNameSource = value ? "steam" : "nextmoe");
            _scheduleScraperSave(immediate: true);
          },
          dense: true,
        ),
      ),
    );
  }

  Widget _nextmoeSourceCard() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _srcCard(
          key: const ValueKey("nextmoe"),
          index: 0,
          label: _ScanSettingsPageState._scraperLabels["nextmoe"]!,
          src: "nextmoe",
          draggable: false,
          showSwitch: false,
          credToggle: true,
          credsOpen: _nextmoeCredsOpen,
          onToggleCreds: () =>
              _update(() => _nextmoeCredsOpen = !_nextmoeCredsOpen),
        ),
        if (_nextmoeCredsOpen) ...[
          _patchNameSourceCard(),
          _nextmoeCredentialSettings(),
        ],
      ],
    );
  }
  List<String> get _classicScraperOrder => classicScrapers(_scraperOrder);

  void _reorderClassicSources(int oldIndex, int newIndex) {
    _update(() => _scraperOrder = reorderScrapers(_scraperOrder, oldIndex, newIndex));
    _scheduleScraperSave(immediate: true);
  }

  Widget _srcCard({
    required Key key,
    required int index,
    required String label,
    required String src,
    bool draggable = true,
    bool showSwitch = true,
    bool credToggle = false,
    bool credsOpen = false,
    VoidCallback? onToggleCreds,
  }) {
    final enabled = _sources[src] ?? false;
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: key,
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 2, 6, 2),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color:
              enabled ? cs.primary.withValues(alpha: 0.28) : cardBorder(context),
        ),
      ),
      child: Row(
        children: [
          if (draggable)
            ReorderableDragStartListener(
              index: index,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Icon(
                  Icons.drag_handle,
                  color: hintColor(context),
                  size: 20,
                ),
              ),
            )
          else
            const SizedBox(width: 8),
          const SizedBox(width: 4),
          scraperSourceIcon(context, src),
          const SizedBox(width: AppGap.md),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14),
            ),
          ),
          if (credToggle)
            IconButton(
              tooltip: credsOpen ? "收起凭据" : "填写凭据",
              visualDensity: VisualDensity.compact,
              color: credsOpen ? cs.primary : hintColor(context),
              icon: AnimatedRotation(
                turns: credsOpen ? 0.5 : 0,
                duration: const Duration(milliseconds: 180),
                child: const Icon(Icons.expand_more_rounded, size: 20),
              ),
              onPressed: onToggleCreds,
            ),
          if (showSwitch)
            Switch(
              value: enabled,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (v) {
                _update(() => _sources[src] = v);
                _scheduleScraperSave(immediate: true);
              },
            )
          else
            const SizedBox(width: 10),
        ],
      ),
    );
  }
}
