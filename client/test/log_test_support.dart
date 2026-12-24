import 'package:sena_repo/models/log_models.dart';
import 'package:sena_repo/services/logger_service.dart';

extension LogTestSupport on LoggerService {
  Future<String> exportEntries(LogViewerAccess access, {String? query}) async {
    if (!access.isUsable) return "";
    final needle = (query ?? "").trim().toLowerCase();
    final lines = <String>[];
    for (final file in (await listFiles(access)).reversed) {
      final entries = await readEntries(access, file, limit: 0x7fffffff);
      for (final entry in entries.reversed) {
        if (needle.isNotEmpty && !entry.raw.toLowerCase().contains(needle)) {
          continue;
        }
        lines.add(entry.raw);
      }
    }
    return lines.join("\n");
  }
}
