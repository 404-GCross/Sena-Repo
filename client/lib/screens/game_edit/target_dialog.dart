part of '../game_edit_screen.dart';

class _GameTargetDialog extends StatefulWidget {
  final ApiClient api;
  final GameDetail game;
  final GameVersion? version;

  const _GameTargetDialog(this.api, this.game, this.version);

  @override
  State<_GameTargetDialog> createState() => _GameTargetDialogState();
}

class _GameTargetDialogState extends State<_GameTargetDialog> {
  final _query = TextEditingController();
  List<GameSummary>? _results;
  int _request = 0;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final request = ++_request;
    setState(() => _results = null);
    try {
      final games = await widget.api.searchGameTargets(_query.text.trim());
      if (!mounted || request != _request) return;
      setState(() => _results = games.where((g) => g.id != widget.game.id).toList());
    } catch (error) {
      if (!mounted || request != _request) return;
      await showFeedbackDialog(context, '搜索游戏失败：$error', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final version = widget.version;
    final query = _query.text.trim();
    final games = _results;
    return AlertDialog(
      title: Text(version == null ? '合并到哪个游戏？' : '移动「${version.filename}」'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (version == null) ...[
              Text(
                '当前游戏的所有版本将移至目标游戏，当前游戏将被删除。',
                style: AppText.label.copyWith(color: hintColor(context)),
              ),
              const SizedBox(height: 8),
            ],
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _query,
                    autofocus: true,
                    decoration: const InputDecoration(labelText: '搜索游戏名称', isDense: true),
                    onSubmitted: (_) => _search(),
                    onChanged: (_) => setState(() {
                      _request++;
                      _results = null;
                    }),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(icon: const Icon(Icons.search, size: 18), onPressed: _search),
              ],
            ),
            const SizedBox(height: 8),
            if (games != null && games.isNotEmpty)
              SizedBox(
                height: 250,
                child: ListView.builder(
                  itemCount: games.length,
                  itemBuilder: (_, i) {
                    final game = games[i];
                    return ListTile(
                      title: Text(game.name, style: const TextStyle(fontSize: 13)),
                      subtitle: Text(
                        '${game.companyName ?? ''} · ${game.platformSummary}',
                        style: const TextStyle(fontSize: 11),
                      ),
                      onTap: () => Navigator.pop(context, game.id),
                    );
                  },
                ),
              ),
            if (games != null && games.isEmpty && query.isNotEmpty)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text('无结果', style: TextStyle(color: hintColor(context))),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        if (version != null || query.isNotEmpty)
          TextButton.icon(
            icon: const Icon(Icons.add, size: 16),
            label: Text(version == null ? '创建新条目并合并' : '创建新条目并移入'),
            onPressed: () async {
              final id = await showNewGameDialog(
                context,
                api: widget.api,
                title: version == null ? '创建合并目标' : '创建目标条目',
                initialQuery: query.isEmpty ? widget.game.name : query,
              );
              if (id != null && context.mounted) Navigator.pop(context, id);
            },
          ),
      ],
    );
  }
}
