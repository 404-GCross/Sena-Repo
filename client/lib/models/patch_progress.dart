enum PatchStage {
  readingGame('读取游戏目录'),
  requestingLink('获取补丁下载链接'),
  checkingCache('校验缓存补丁'),
  downloading('下载补丁'),
  retrying('等待重试下载'),
  readingArchive('读取补丁清单'),
  readingCachedArchive('已复用补丁，读取清单'),
  hashing('校验补丁文件'),
  analyzing('服务端分析补丁规则'),
  analyzingLocal('服务端读取本地补丁并分析规则'),
  extracting('解压补丁'),
  installing('写入补丁文件'),
  cancelling('正在取消'),
  paused('已暂停'),
  failed('注入失败');

  const PatchStage(this.label);
  final String label;
}

class PatchProgress {
  const PatchProgress(
    this.stage, {
    this.received = 0,
    this.total = 0,
    this.speed = 0,
    this.extractedFraction,
    this.error,
    this.analysisStartedAt,
    this.entries,
  });

  factory PatchProgress.analysis({required bool local}) => PatchProgress(
    local ? PatchStage.analyzingLocal : PatchStage.analyzing,
    analysisStartedAt: DateTime.now(),
  );

  final PatchStage stage;
  final int received, total, speed;
  final double? extractedFraction;
  final String? error;
  final DateTime? analysisStartedAt;
  final int? entries;

  bool get downloading => stage == PatchStage.downloading;
  bool get measuringBytes =>
      downloading ||
      stage == PatchStage.hashing ||
      stage == PatchStage.checkingCache;
  bool get analyzing =>
      stage == PatchStage.analyzing || stage == PatchStage.analyzingLocal;

  double? get fraction {
    if (measuringBytes && total > 0) {
      return (received / total).clamp(0.0, 1.0).toDouble();
    }
    return extractedFraction?.clamp(0.0, 1.0).toDouble();
  }
}
