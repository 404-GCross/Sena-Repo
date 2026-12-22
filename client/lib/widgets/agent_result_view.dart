import 'package:flutter/material.dart';

import '../utils/theme_utils.dart';
import 'app_dialog.dart';
import 'app_shell.dart';
import 'task_progress_actions.dart';

class AgentResultView extends StatelessWidget {
  const AgentResultView({
    super.key,
    required this.job,
    required this.items,
    required this.bucket,
    required this.offset,
    required this.loading,
    required this.busy,
    required this.control,
    required this.onStopped,
    required this.onPage,
    required this.refresh,
    required this.onRetry,
    required this.onRetryBucket,
    required this.onArtwork,
    required this.onReview,
    required this.onIgnore,
    required this.statusLabel,
    required this.reviewStatuses,
    required this.recordDetails,
  });

  final Map<String, dynamic> job;
  final List<Map> items;
  final String bucket;
  final int offset;
  final bool loading, busy;
  final TaskControl control;
  final ValueChanged<Map<String, dynamic>> onStopped;
  final void Function(String, int) onPage;
  final Future<void> Function() refresh, onRetry;
  final Future<void> Function(String) onRetryBucket;
  final Future<void> Function(int, String) onArtwork;
  final Future<void> Function(int) onReview;
  final Future<void> Function(List<int>) onIgnore;
  final String Function(dynamic) statusLabel;
  final Set<String> reviewStatuses;
  final Widget Function(Map) recordDetails;

  int _number(Object? value, [int fallback = 0]) =>
      value is int ? value : fallback;

  int count(String state) {
    final counts = job['item_counts'];
    return counts is Map ? _number(counts[state]) : 0;
  }

  int get preparationFailures => _number(job['preparation_failed']);
  bool get active => taskActive(job['status']);
  bool get detailed => job['result_version'] == 2;
  static const categories = {
    'incomplete': '待补全',
    'review': '待确认',
    'failed': '失败',
    'unfinished': '未完成',
  };

  Future<void> taskDetails(BuildContext context) async {
    final preparation = _number(job['preparation_count']);
    final showRecords = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AppDialog(
        section: '智能体 · ${statusLabel(job['kind'])}',
        title: '任务详情',
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${taskStateLabel(job['status'])} · 模型请求 ${job['calls']} 次 · ${job['tokens']} Token',
            ),
            const SizedBox(height: 8),
            SelectableText('${job['message'] ?? ''}'),
            if (preparation > 0)
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(
                  '目录与准备记录 $preparation 条 · $preparationFailures 条待核实',
                ),
              ),
          ],
        ),
      ),
    );
    if (showRecords == true && context.mounted) onPage('preparation', 0);
  }

  Widget progress(BuildContext context) {
    final current = job['current_item'] is Map ? job['current_item'] : null;
    final total = _number(job['item_total'], items.length);
    final processed =
        count('success') +
        count('failed') +
        count('ignored') +
        count('review') +
        count('incomplete');
    final status = job['status'];
    final heading = switch (status) {
      'running' => current == null ? '正在准备扫描' : '正在扫描：${current['name']}',
      'pending' => '等待开始扫描',
      'completed' => '扫描完成',
      'cancelled' => '扫描已停止',
      'stopping' => '正在停止扫描',
      'failed' => '任务失败',
      _ => taskStateLabel(status),
    };
    final cs = Theme.of(context).colorScheme;
    final stats = [
      if (active && job['plan_known'] == true)
        '已处理 $processed / $total 项'
      else if (active && total == 0)
        '正在准备条目清单'
      else ...[
        '成功 ${count('success')} 项',
        if (detailed) '待补全 ${count('incomplete')} 项',
        if (detailed) '待确认 ${count('review')} 项',
        '失败 ${count('failed')} 项',
      ],
      if (count('unfinished') > 0) '未完成 ${count('unfinished')} 项',
      if (count('ignored') > 0) '已忽略 ${count('ignored')} 项',
    ];
    return AppSurface(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '智能体 · ${statusLabel(job['kind'])}',
                  style: AppText.label,
                ),
              ),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: (status == 'completed' ? Colors.green : cs.primary)
                      .withValues(alpha: .12),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 3,
                    horizontal: 9,
                  ),
                  child: Text(taskStateLabel(status), style: AppText.label),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(heading, style: AppText.title),
          const SizedBox(height: 10),
          LinearProgressIndicator(
            borderRadius: BorderRadius.circular(6),
            value: total > 0 && (job['plan_known'] == true || !active)
                ? processed / total
                : active
                ? null
                : 0,
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(stats.join(' · '), style: AppText.bodySmall),
              ),
              if (active)
                TaskStopButton(
                  control: control,
                  status: status,
                  onChanged: onStopped,
                  confirmStop: true,
                ),
              if (job['can_retry'] == true)
                TextButton(
                  onPressed: busy
                      ? null
                      : () async {
                          if (await confirmAppAction(
                                    context,
                                    section: '智能体任务',
                                    title: '重试未完成条目？',
                                    message:
                                        '重试失败或未完成的条目。若任务在生成条目清单前中断，将重新准备扫描。',
                                    action: '重试',
                                  ) ==
                                  true &&
                              context.mounted) {
                            await onRetry();
                          }
                        },
                  child: const Text('重试未完成'),
                ),
            ],
          ),
          if (preparationFailures > 0)
            TextButton(
              onPressed: () => onPage('preparation', 0),
              child: Text('目录检查有 $preparationFailures 条待核实 ›'),
            ),
        ],
      ),
    );
  }

  Widget filters(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final choices = {
      'all': '全部',
      if (active) 'scanning': '扫描中',
      if (detailed && active) 'waiting': '等待 ${count('waiting')}',
      'success': '成功 ${count('success')}',
      if (detailed) 'incomplete': '待补全 ${count('incomplete')}',
      if (detailed) 'review': '待确认 ${count('review')}',
      'failed': '失败 ${count('failed')}',
      if (detailed && (count('ignored') > 0 || bucket == 'ignored'))
        'ignored': '已忽略 ${count('ignored')}',
      if (detailed && count('unfinished') > 0)
        'unfinished': '未完成 ${count('unfinished')}',
    };
    return AppSurface(
      radius: AppRadius.md,
      padding: const EdgeInsets.all(4),
      child: Wrap(
        alignment: WrapAlignment.center,
        children: [
          for (final entry in choices.entries)
            Semantics(
              selected: bucket == entry.key,
              child: TextButton(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: const Size(0, 40),
                  backgroundColor: bucket == entry.key
                      ? cs.primary.withValues(alpha: .13)
                      : null,
                  foregroundColor: bucket == entry.key
                      ? cs.primary
                      : subTextColor(context),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                onPressed: () => onPage(entry.key, 0),
                child: Text(entry.value, textAlign: TextAlign.center),
              ),
            ),
          if (detailed &&
              !active &&
              categories.containsKey(bucket) &&
              count(bucket) > 0)
            TextButton.icon(
              icon: const Icon(Icons.refresh, size: 17),
              onPressed: busy || loading
                  ? null
                  : () async {
                      final category = bucket;
                      if (await confirmAppAction(
                                context,
                                section: '智能体任务',
                                title: '重试全部${categories[category]}条目？',
                                message:
                                    '将重试这个分类的 ${count(category)} 项，包含其他分页中的条目。',
                                action: '重试',
                              ) ==
                              true &&
                          context.mounted) {
                        await onRetryBucket(category);
                      }
                    },
              label: const Text('重试该分类'),
            ),
        ],
      ),
    );
  }

  Widget coverChecks(Map record, int index, List<Map> checks) {
    final id = record['id'];
    return ExpansionTile(
      key: PageStorageKey('covers:${id is int ? id : 'index:$index'}'),
      title: const Text('候选封面与依据'),
      children: [
        for (final check in checks)
          ListTile(
            dense: true,
            title: Text(
              [
                check['source'],
                if (check['cover'] != null) '#${check['cover']}',
                if (check['width'] != null && check['height'] != null)
                  '${check['width']} × ${check['height']}',
              ].whereType<String>().join(' · '),
            ),
            subtitle: SelectionArea(
              child: Text(
                [
                  check['rejection'],
                  if (check['first_titles'] case final List first)
                    '初读：${first.whereType<String>().join(' / ')}',
                  check['reason'],
                  if (check['printed_titles'] case final List titles) ...titles,
                ].whereType<String>().join(' · '),
              ),
            ),
          ),
      ],
    );
  }

  Iterable<Widget> diagnostics(Map data) sync* {
    const labels = {
      'description': '简介',
      'developer': '开发商',
      'cover': '封面',
      'background': '背景',
    };
    String? deadline(Object? value) {
      if (value is! num ||
          !value.isFinite ||
          value <= 0 ||
          value > 253402300799) {
        return null;
      }
      return DateTime.fromMillisecondsSinceEpoch(
        (value * 1000).round(),
      ).toLocal().toString().split('.').first;
    }

    final lines = <String>[
      if (data['missing_fields'] case final List fields when fields.isNotEmpty)
        '缺失：${fields.map((field) => labels[field]).whereType<String>().join('、')}',
      if (data['artwork_issues'] case final Map issues)
        for (final kind in ['cover', 'background'])
          if (issues[kind] case final String reason) '${labels[kind]}：$reason',
      if (data['background_checks'] case final List checks
          when !(data['artwork_issues'] is Map &&
              data['artwork_issues']['background'] != null))
        for (final check in checks.whereType<Map>())
          if (check['reason'] case final String reason) '背景：$reason',
      if (data['image_retry_at'] case final Map waits)
        for (final kind in ['cover', 'background'])
          if (deadline(waits[kind]) case final String time)
            '${labels[kind]}下次补查：$time',
      if (deadline(data['metadata_retry_at']) case final String time)
        '资料下次补查：$time',
      if (data['model_retry_at'] case final Map waits)
        for (final value in waits.values.toSet())
          if (deadline(value) case final String time) '模型下次重试：$time',
      if (data['evidence_job'] case final int id) '候选依据来自任务 #$id',
    ];
    if (lines.isNotEmpty) {
      yield Align(
        alignment: Alignment.centerLeft,
        child: SelectionArea(child: Text(lines.join('\n'))),
      );
    }
  }

  Widget entry(BuildContext context, Map item) {
    final cs = Theme.of(context).colorScheme;
    final (label, icon, color) = switch (item['state']) {
      'scanning' => ('扫描中', Icons.sync, cs.primary),
      'success' => ('成功', Icons.check, Colors.green.shade700),
      'incomplete' => ('待补全', Icons.image_search, cs.primary),
      'review' => ('待确认', Icons.rule, Colors.orange.shade800),
      'failed' => ('失败', Icons.priority_high, cs.error),
      'ignored' => ('已忽略', Icons.visibility_off_outlined, cs.outline),
      'waiting' => ('等待中', Icons.schedule, cs.outline),
      _ => ('未完成', Icons.pause, cs.outline),
    };
    final records = switch (item['records']) {
      List values => values.whereType<Map>(),
      _ => const <Map>[],
    };
    final ids = [
      for (final r in records)
        if (r['id'] case final int id when reviewStatuses.contains(r['status']))
          id,
    ];
    final gameId = detailed && job['kind'] == 'game' && bucket != 'preparation'
        ? int.tryParse('${item['key']}')
        : null;
    final attention = categories.containsKey(item['state']);
    return ExpansionTile(
      key: PageStorageKey('${job['id']}:$bucket:${item['key']}'),
      leading: DecoratedBox(
        decoration: BoxDecoration(
          color: color.withValues(alpha: .12),
          borderRadius: BorderRadius.circular(9),
        ),
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(icon, color: color, size: 18),
        ),
      ),
      title: Text(
        '${item['name'] ?? item['key']}',
        style: AppText.section,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        [label, item['brief']].whereType<String>().join(' · '),
        style: AppText.bodySmall,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      expandedAlignment: Alignment.centerLeft,
      children: [
        // SelectableText would read the tile's saved expansion bool as a scroll offset.
        for (final (index, r) in records.indexed) ...[
          Align(
            alignment: Alignment.centerLeft,
            child: SelectionArea(
              child: Text('${statusLabel(r['status'])}：${r['summary'] ?? ''}'),
            ),
          ),
          recordDetails(r),
          if (r['data'] case final Map data when detailed) ...diagnostics(data),
          if (r['data'] case {
            'cover_checks': final List<Map> checks,
          } when checks.isNotEmpty)
            coverChecks(r, index, checks),
        ],
        if (records.isEmpty)
          Text(item['state'] == 'scanning' ? '${job['message']}' : '尚无处理记录'),
        if (attention)
          Wrap(
            children: [
              if (gameId != null && !active) ...[
                if (item['retry_artwork'] case final List kinds)
                  for (final kind in ['cover', 'background'])
                    if (kinds.contains(kind))
                      TextButton(
                        onPressed: busy ? null : () => onArtwork(gameId, kind),
                        child: Text(kind == 'cover' ? '仅重试封面' : '仅重试背景'),
                      ),
                TextButton(
                  onPressed: busy ? null : () => onReview(gameId),
                  child: const Text('核对游戏资料'),
                ),
              ],
              if (ids.isNotEmpty)
                TextButton(
                  onPressed: busy ? null : () => onIgnore(ids),
                  child: const Text('忽略此项'),
                ),
            ],
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final successes = items.where((r) => r['state'] == 'success').toList();
    final collapse =
        bucket == 'all' &&
        successes.isNotEmpty &&
        successes.length < items.length;
    final pageSize = _number(job['page_size'], 30);
    return Scaffold(
      appBar: AppBar(
        title: const Text('分析结果'),
        actions: [
          TextButton(
            onPressed: () => taskDetails(context),
            child: const Text('任务详情'),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: refresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(16),
          children: [
            progress(context),
            const SizedBox(height: 12),
            filters(context),
            const SizedBox(height: 12),
            if (bucket == 'preparation')
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text('目录与准备记录 · 不计入条目数'),
              ),
            AppSurface(
              child: Material(
                type: MaterialType.transparency,
                child: Column(
                  children: [
                    if (items.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(
                          loading
                              ? '读取中…'
                              : bucket == 'scanning' &&
                                    job['current_item'] is Map
                              ? '正在扫描目录：${job['current_item']['name']}'
                              : bucket == 'failed'
                              ? '暂无失败条目'
                              : bucket == 'success'
                              ? '暂无成功条目'
                              : '暂无条目结果',
                        ),
                      ),
                    for (final row in items)
                      if (!collapse || row['state'] != 'success')
                        entry(context, row),
                    if (collapse)
                      ExpansionTile(
                        key: PageStorageKey(
                          'success:${job['id']}:$bucket:$offset',
                        ),
                        title: Text(
                          '${job['has_more'] == true || offset > 0 ? '本页' : '已'}成功 ${successes.length} 项',
                        ),
                        children: [
                          for (final row in successes) entry(context, row),
                        ],
                      ),
                  ],
                ),
              ),
            ),
            if (bucket != 'preparation')
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  '按条目计数 · 点开条目可查看依据',
                  textAlign: TextAlign.center,
                  style: AppText.caption.copyWith(color: hintColor(context)),
                ),
              ),
            if (offset > 0 || job['has_more'] == true)
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  TextButton(
                    onPressed: offset > 0
                        ? () => onPage(bucket, offset - pageSize)
                        : null,
                    child: const Text('上一页'),
                  ),
                  TextButton(
                    onPressed: job['has_more'] == true
                        ? () => onPage(bucket, offset + pageSize)
                        : null,
                    child: const Text('下一页'),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
