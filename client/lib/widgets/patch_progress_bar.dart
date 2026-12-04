import 'dart:async';
import 'package:flutter/material.dart';
import '../models/patch_progress.dart';
import '../utils/theme_utils.dart';

String formatPatchSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1048576) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1073741824) return '${(bytes / 1048576).toStringAsFixed(1)} MB';
  return '${(bytes / 1073741824).toStringAsFixed(1)} GB';
}

class PatchProgressBar extends StatefulWidget {
  const PatchProgressBar(this.progress, {super.key});
  final PatchProgress progress;

  @override
  State<PatchProgressBar> createState() => _PatchProgressBarState();
}

class _PatchProgressBarState extends State<PatchProgressBar> {
  Timer? _timer;

  void _trackAnalysis() {
    _timer?.cancel();
    if (widget.progress.analyzing) {
      _timer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => setState(() {}),
      );
    }
  }

  @override
  void initState() {
    super.initState();
    _trackAnalysis();
  }

  @override
  void didUpdateWidget(PatchProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.progress.stage != widget.progress.stage) _trackAnalysis();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.progress;
    final value = p.fraction;
    final analysisStarted = p.analysisStartedAt;
    final style = AppText.bodySmall.copyWith(color: hintColor(context));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: value,
            minHeight: 4,
            semanticsLabel: p.stage.label,
            backgroundColor: cardBorder(context),
          ),
        ),
        const SizedBox(height: 4),
        Row(
          children: [
            Expanded(
              child: Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    value == null
                        ? p.stage.label
                        : '${p.stage.label} ${(value * 100).floor()}%',
                    style: AppText.bodySmall.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (p.measuringBytes && (p.received > 0 || p.total > 0))
                    Text(
                      p.total > 0
                          ? '${formatPatchSize(p.received)} / ${formatPatchSize(p.total)}'
                          : '${p.downloading ? '已下载' : '已读取'} ${formatPatchSize(p.received)}',
                      style: style,
                    ),
                  if (p.entries != null)
                    Text('已读取 ${p.entries} 项', style: style),
                ],
              ),
            ),
            if (p.downloading && p.speed > 0)
              Text('${formatPatchSize(p.speed)}/s', style: style),
            if (analysisStarted != null)
              Text(
                '已等待 ${DateTime.now().difference(analysisStarted).inSeconds.clamp(0, 1 << 31)} 秒',
                style: style,
              ),
          ],
        ),
      ],
    );
  }
}
