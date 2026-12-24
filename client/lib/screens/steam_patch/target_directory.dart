part of '../steam_patch_screen.dart';

class _TargetDirectoryEntry {
  final String path;
  final String name;
  final int depth;

  const _TargetDirectoryEntry({
    required this.path,
    required this.name,
    required this.depth,
  });
}

class _TargetDirectoryPickerDialog extends StatefulWidget {
  final String rootPath;
  final String currentPath;

  const _TargetDirectoryPickerDialog({
    required this.rootPath,
    required this.currentPath,
  });

  @override
  State<_TargetDirectoryPickerDialog> createState() =>
      _TargetDirectoryPickerDialogState();
}

class _TargetDirectoryPickerDialogState
    extends State<_TargetDirectoryPickerDialog> {
  late final Future<List<_TargetDirectoryEntry>> _directories;

  @override
  void initState() {
    super.initState();
    _directories = _loadDirectories();
  }

  Future<List<_TargetDirectoryEntry>> _loadDirectories() async {
    final root = Directory(widget.rootPath);
    if (!await root.exists()) {
      throw Exception("游戏目录不存在: ${widget.rootPath}");
    }
    final entries = <_TargetDirectoryEntry>[
      const _TargetDirectoryEntry(path: "", name: "游戏根目录", depth: 0),
    ];
    const maxDepth = 8;
    const maxEntries = 800;

    Future<void> walk(Directory dir, String relativePath, int depth) async {
      if (depth >= maxDepth || entries.length >= maxEntries) return;
      final children = <Directory>[];
      try {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is Directory) children.add(entity);
        }
      } catch (_) {
        return;
      }
      children.sort(
        (a, b) => _pathBasename(a.path)
            .toLowerCase()
            .compareTo(_pathBasename(b.path).toLowerCase()),
      );
      for (final child in children) {
        if (entries.length >= maxEntries) return;
        final name = _pathBasename(child.path);
        if (name.isEmpty) continue;
        final childRelativePath =
            relativePath.isEmpty ? name : "$relativePath/$name";
        entries.add(
          _TargetDirectoryEntry(
            path: childRelativePath,
            name: name,
            depth: depth + 1,
          ),
        );
        await walk(child, childRelativePath, depth + 1);
      }
    }

    await walk(root, "", 0);
    return entries;
  }

  String get _currentPath =>
      widget.currentPath.replaceAll("\\", "/").replaceAll(RegExp(r"^/+|/+$"), "");

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: SizedBox(
        width: size.width > 760 ? 640 : size.width - 32,
        height: size.height > 700 ? 620 : size.height - 48,
        child: AppSurface(
          radius: AppRadius.xl,
          blur: true,
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 16, 14),
                child: Row(
                  children: [
                    Icon(Icons.folder_open_rounded, color: cs.primary),
                    const SizedBox(width: AppGap.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text("选择目标子目录", style: AppText.title),
                          const SizedBox(height: 3),
                          Text(
                            widget.rootPath,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppText.caption.copyWith(color: hintColor(context)),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: "关闭",
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: cardBorder(context)),
              Expanded(
                child: FutureBuilder<List<_TargetDirectoryEntry>>(
                  future: _directories,
                  builder: (context, snapshot) {
                    if (snapshot.connectionState != ConnectionState.done) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    if (snapshot.hasError) {
                      return Center(
                        child: Padding(
                          padding: const EdgeInsets.all(AppGap.lg),
                          child: Text(
                            "读取目录失败：${snapshot.error}",
                            textAlign: TextAlign.center,
                            style: AppText.bodySmall.copyWith(color: Colors.red[700]),
                          ),
                        ),
                      );
                    }
                    final dirs = snapshot.data ?? const <_TargetDirectoryEntry>[];
                    return ListView.builder(
                      padding: const EdgeInsets.all(12),
                      itemCount: dirs.length,
                      itemBuilder: (context, index) {
                        final item = dirs[index];
                        final selected = item.path == _currentPath;
                        return Padding(
                          padding: EdgeInsets.only(left: item.depth * 18.0, bottom: 4),
                          child: Material(
                            color: selected
                                ? cs.primary.withValues(alpha: 0.14)
                                : item.path.isEmpty
                                    ? cs.primary.withValues(alpha: 0.06)
                                    : Colors.transparent,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(AppRadius.sm),
                              onTap: () => Navigator.pop(context, item.path),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                child: Row(
                                  children: [
                                    Icon(
                                      item.path.isEmpty
                                          ? Icons.home_rounded
                                          : Icons.folder_rounded,
                                      size: 17,
                                      color: selected ? cs.primary : hintColor(context),
                                    ),
                                    const SizedBox(width: AppGap.sm),
                                    Expanded(
                                      child: Text(
                                        item.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: AppText.bodySmall.copyWith(
                                          color: selected
                                              ? cs.primary
                                              : sectionTextColor(context),
                                          fontWeight: selected
                                              ? FontWeight.w800
                                              : FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                    if (selected)
                                      Icon(Icons.check_rounded, size: 18, color: cs.primary),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _pathBasename(String path) {
  final normalized = path.replaceAll("\\", "/");
  final parts = normalized.split("/").where((part) => part.isNotEmpty).toList();
  return parts.isEmpty ? normalized : parts.last;
}

class _PatchTreeNodeRow extends StatelessWidget {
  final Map<String, dynamic> node;
  final String selectedPath;
  final ValueChanged<String>? onSelectDirectory;

  const _PatchTreeNodeRow({
    required this.node,
    required this.selectedPath,
    this.onSelectDirectory,
  });

  @override
  Widget build(BuildContext context) {
    final type = (node["type"] ?? "file").toString();
    final isDir = type == "dir";
    final depth = int.tryParse((node["depth"] ?? 0).toString()) ?? 0;
    final size = int.tryParse((node["size"] ?? 0).toString()) ?? 0;
    final name = (node["name"] ?? node["path"] ?? "").toString();
    final path = (node["path"] ?? "").toString();
    final selected = isDir && path == selectedPath;
    return Padding(
      padding: EdgeInsets.only(left: depth * 18.0, bottom: 3),
      child: Material(
        color: selected
            ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.14)
            : isDir
                ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.06)
                : Colors.transparent,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: isDir && onSelectDirectory != null
              ? () => onSelectDirectory!(path)
              : null,
          child: Container(
            constraints: const BoxConstraints(minHeight: 30),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Row(
              children: [
                Icon(
                  isDir ? Icons.folder_rounded : Icons.insert_drive_file_outlined,
                  size: 16,
                  color: isDir ? Theme.of(context).colorScheme.primary : hintColor(context),
                ),
                const SizedBox(width: AppGap.sm),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.bodySmall.copyWith(
                      color: isDir ? sectionTextColor(context) : subTextColor(context),
                      fontWeight: isDir ? FontWeight.w800 : FontWeight.w500,
                    ),
                  ),
                ),
                if (selected)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Icon(
                      Icons.check_rounded,
                      size: 17,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  )
                else if (isDir && onSelectDirectory != null)
                  Text(
                    "作为源目录",
                    style: AppText.caption.copyWith(
                      color: Theme.of(context).colorScheme.primary,
                      fontWeight: FontWeight.w800,
                    ),
                  )
                else if (!isDir && size > 0)
                  Text(
                    _formatPatchBytes(size),
                    style: AppText.caption.copyWith(color: hintColor(context)),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PatchRiskTile extends StatelessWidget {
  final Map<String, dynamic> risk;

  const _PatchRiskTile({required this.risk});

  @override
  Widget build(BuildContext context) {
    final level = (risk["level"] ?? "info").toString();
    final color = level == "danger"
        ? Colors.red
        : level == "warning"
            ? Colors.orange
            : Theme.of(context).colorScheme.primary;
    return Container(
      margin: const EdgeInsets.only(bottom: AppGap.sm),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: color.withValues(alpha: 0.18)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            level == "danger" ? Icons.error_outline_rounded : Icons.info_outline_rounded,
            size: 18,
            color: color,
          ),
          const SizedBox(width: AppGap.sm),
          Expanded(
            child: Text(
              (risk["message"] ?? "").toString(),
              style: AppText.bodySmall.copyWith(color: color, height: 1.35, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }
}

String _formatPatchBytes(int bytes) {
  if (bytes < 1024) return "$bytes B";
  if (bytes < 1048576) return "${(bytes / 1024).toStringAsFixed(1)} KB";
  if (bytes < 1073741824) return "${(bytes / 1048576).toStringAsFixed(1)} MB";
  return "${(bytes / 1073741824).toStringAsFixed(1)} GB";
}
