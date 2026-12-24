part of '../settings_screen.dart';

extension _ScanProgress on _ScanSettingsPageState {
  Widget _jobStatusIcon(Object? status) {
    switch (status?.toString()) {
      case "running":
        return Icon(Icons.sync, size: 24, color: Colors.blue[300]);
      case "completed":
        return Icon(Icons.check_circle, size: 24, color: Colors.green[300]);
      case "failed":
        return Icon(Icons.error, size: 24, color: Colors.red[300]);
      default:
        return Icon(Icons.schedule, size: 24, color: subTextColor(context));
    }
  }

  Future<void> _confirmEmptyRoot(int root, String run) async {
    final scope = widget.api.sessionScope;
    final ok = await confirmDestructiveAction(context, section: '游戏库　/　扫描',
        title: '游戏目录 #$root 确实已搬空？', action: '确认已搬空',
        message: '如果是挂载掉线，请取消并恢复挂载。确认后会重新检查该目录，只将确实消失的扫描条目标为已移除，不删除文件。');
    if (!mounted || ok != true || scope != widget.api.sessionScope) return;
    try {
      final uri = Uri.parse('${widget.api.baseUrl}/api/roots/$root/refresh')
          .replace(queryParameters: {'confirm_empty': 'true', 'after_run': run});
      final resp = await http.post(uri, headers: widget.api.headers);
      if (!mounted || scope != widget.api.sessionScope) return;
      if (resp.statusCode != 200) throw Exception(_responseMessage(resp));
      await _loadScanStatus();
    } catch (e) {
      if (mounted) await showFeedbackDialog(context, '$e', error: true);
    }
  }

  Widget _buildScanStatusCard() {
    final status = _scanStatus!["status"]?.toString() ?? "idle";
    final total = (_scanStatus!["roots_total"] as num?)?.toInt() ?? 0;
    final completed = (_scanStatus!["roots_completed"] as num?)?.toInt() ?? 0;
    final progress = total > 0
        ? (completed / total).clamp(0.0, 1.0).toDouble()
        : null;
    final isActive = taskActive(status);
    final id = _scanStatus!['run_id'];
    final control = id is String ? TaskControl(widget.api,'/api/roots/scan-status','/api/roots/scan-status/$id/stop',id,idField:'run_id') : null;
    final title = switch (status) {
      "pending" => "常规扫描排队中...",
      "running" => "常规扫描中...",
      'stopping' => '正在停止…',
      'cancelled' => '常规扫描已停止',
      "completed" => "常规扫描完成",
      "failed" => "常规扫描失败",
      _ => "扫描状态未知",
    };

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cardBorder(context)),
      ),
      child: TaskProgressCardBody(
          actions: [if(control!=null) ...[
            TextButton(onPressed:()=>showTaskDetails(context,'常规游戏库扫描',control,_scanStatus!),child:const Text('查看详情')),
            if (status == 'failed' && id is String)
              for (final root in (_scanStatus!['empty_roots'] as List? ?? []).whereType<int>())
                TextButton(onPressed: () => _confirmEmptyRoot(root, id), child: Text('确认目录 #$root 已搬空')),
            if(isActive) TaskStopButton(key:ValueKey(id),control:control,status:status,onChanged:(next){_update((){_scrapeAfterScan=false;_scanStatus=next;});}),
          ]],header:Row(
            children: [
              Icon(
                isActive
                    ? Icons.sync
                    : (status == "failed" ? Icons.error : Icons.check_circle),
                size: 24,
                color: isActive
                    ? Colors.blue[300]
                    : (status == "failed" ? Colors.red[300] : Colors.green[300]),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: AppText.body.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          progress:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[if (_scanStatus!["current_root"] != null) ...[
            const SizedBox(height: 4),
            Text(
              "正在处理: ${_scanStatus!["current_root"]}",
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppText.label.copyWith(color: hintColor(context)),
            ),
          ],
          if (_scanStatus!["message"] != null && !isActive) ...[
            const SizedBox(height: 4),
            Text(
              _scanStatus!["message"].toString(),
              style: AppText.label.copyWith(color: hintColor(context)),
            ),
          ],
          if (progress != null && isActive) ...[
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 6,
                backgroundColor: cardBorder(context),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              "$completed / $total 个目录",
              style: AppText.label.copyWith(color: hintColor(context)),
            ),
          ],
        ]),
      ),
    );
  }

  int _jobInt(String key, [String? fallbackKey]) {
    final value = _scrapeJob?[key] ??
        (fallbackKey == null ? null : _scrapeJob?[fallbackKey]);
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? "") ?? 0;
  }

  String? _jobText(String key) {
    final value = _scrapeJob?[key];
    final text = value?.toString().trim() ?? "";
    return text.isEmpty ? null : text;
  }

  String _scrapeStageLabel(String? stage) => switch (stage) {
        "queued" => "排队中",
        "started" => "已开始",
        "game" => "准备处理游戏",
        "reuse_metadata" => "复用已有元数据",
        "reused" => "已复用已有元数据",
        "search" => "搜索元数据",
        "matched" => "已匹配结果",
        "search_timeout" => "搜索超时",
        "search_failed" => "搜索失败",
        "download_cover" => "下载封面",
        "download_hero" => "下载背景图",
        "apply_metadata" => "写入元数据",
        "completed_game" => "单个游戏完成",
        "game_timeout" => "单个游戏超时",
        "game_failed" => "单个游戏失败",
        "completed" => "任务完成",
        "cancelled" => "已取消",
        "interrupted" => "服务重启中断",
        "stale" => "心跳超时",
        "failed" => "任务失败",
        null => "未知阶段",
        _ => stage,
      };

  String _scrapeSourceLabel(String? source) {
    if (source == null) return "";
    if (source == "metadata_cache") return "已有元数据";
    return _ScanSettingsPageState._scraperLabels[source] ?? source;
  }

  String _formatScrapeTime(String? raw) {
    if (raw == null || raw.isEmpty) return "";
    try {
      final value = DateTime.parse(raw).toLocal();
      String two(int input) => input.toString().padLeft(2, "0");
      return "${two(value.hour)}:${two(value.minute)}:${two(value.second)}";
    } catch (_) {
      return raw;
    }
  }

  Widget _scrapeMetaChip(String label, String value) => Container(
        constraints: const BoxConstraints(maxWidth: 420),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: cardBorder(context).withValues(alpha: 0.28),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          "$label: $value",
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppText.label.copyWith(color: subTextColor(context)),
        ),
      );

  Widget _buildScrapeJobStatusCard() {
    final job = _scrapeJob;
    if (job == null) return const SizedBox.shrink();
    final status = _jobText("status") ?? "unknown";
    final total = _jobInt("total_games");
    final processed = _jobInt("processed_games", "completed_games");
    final successful = _jobInt("successful_games");
    final failed = _jobInt("failed_games");
    final currentGame = _jobText("current_game");
    final currentGameId = _jobInt("current_game_id");
    final currentSource = _scrapeSourceLabel(_jobText("current_source"));
    final currentQuery = _jobText("current_query");
    final currentStage = _scrapeStageLabel(_jobText("current_stage"));
    final lastError = _jobText("last_error");
    final heartbeat = _formatScrapeTime(_jobText("heartbeat_at"));
    final progress =
        total > 0 ? (processed / total).clamp(0.0, 1.0).toDouble() : null;
    final active = taskActive(status);
    final id=job['id'] as int;
    final control=TaskControl(widget.api,'/api/scrape/jobs/$id','/api/scrape/jobs/$id/cancel',id);
    final chips = <Widget>[];
    if (currentSource.isNotEmpty) {
      chips.add(_scrapeMetaChip("来源", currentSource));
    }
    chips.add(_scrapeMetaChip("阶段", currentStage));
    if (currentQuery != null) chips.add(_scrapeMetaChip("查询", currentQuery));
    if (heartbeat.isNotEmpty) chips.add(_scrapeMetaChip("心跳", heartbeat));

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cardBorder(context)),
      ),
      child: TaskProgressCardBody(
          actions:[TextButton(onPressed:()=>showTaskDetails(context, '刮削任务',control,job),child:const Text('查看详情')),
            if(active) TaskStopButton(key:ValueKey(id),control:control,status:status,onChanged:(next)=>_update(()=>_scrapeJob={...job,...next})),
          ],header:Row(
            children: [
              _jobStatusIcon(status),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _jobStatusLabel(status),
                      style: AppText.body.copyWith(fontWeight: FontWeight.w600),
                    ),
                    if (currentGame != null)
                      Text(
                        currentGameId > 0
                            ? "正在处理: #$currentGameId $currentGame"
                            : "正在处理: $currentGame",
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.label.copyWith(color: hintColor(context)),
                      ),
                  ],
                ),
              ),
            ],
          ),
          progress:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[if (progress != null) ...[
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 6,
                backgroundColor: cardBorder(context),
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                Text(
                  "$processed / $total 已处理",
                  style: AppText.label.copyWith(color: hintColor(context)),
                ),
                if (successful > 0)
                  Text(
                    "成功: $successful",
                    style: AppText.label.copyWith(color: Colors.green[300]),
                  ),
                if (failed > 0)
                  Text(
                    "失败: $failed",
                    style: AppText.label.copyWith(color: Colors.red[300]),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          Wrap(spacing: 8, runSpacing: 8, children: chips),
          if (lastError != null) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.red.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.red.withValues(alpha: 0.25)),
              ),
              child: Text(
                lastError,
                style: AppText.label.copyWith(color: Colors.red[300]),
              ),
            ),
          ],
          if (status == "completed") _buildCompletedSummary(),
        ]),
      ),
    );
  }

  Widget _buildCompletedSummary() {
    final failed = _jobInt("failed_games");
    final successful = _jobInt("successful_games");
    final total = _jobInt("total_games");
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Icon(Icons.check_circle, size: 16, color: Colors.green[300]),
          const SizedBox(width: 6),
          Text(
            "${successful > 0 ? successful : total - failed} 成功, $failed 失败",
            style: AppText.label.copyWith(color: subTextColor(context)),
          ),
        ],
      ),
    );
  }

  String _jobStatusLabel(Object? status) {
    switch (status?.toString()) {
      case "pending":
        return "等待开始...";
      case "running":
        return "正在刮削...";
      case "completed":
        return "刮削完成";
      case 'stopping':
        return '正在停止…';
      case 'cancelled':
        return '刮削已停止';
      case "failed":
        return "刮削失败";
      default:
        return status?.toString() ?? "未知";
    }
  }
}
