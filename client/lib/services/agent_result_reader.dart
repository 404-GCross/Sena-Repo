import '../models/log_models.dart';
import 'logger_service.dart';

class AgentResultReader {
  AgentResultReader(this.logger);

  final LoggerService logger;
  String? _lastWarning;

  List<Map> read(int jobId, Map job) {
    final problems = <String>{};
    final grouped = job['items'] != null;
    final raw = job['items'] ?? job['results'] ?? const [];
    if (raw is! List) {
      throw const FormatException('任务结果列表格式异常');
    }

    Map invalid(String field) {
      problems.add(field);
      return const {'status': 'invalid', 'summary': '该条记录解析失败'};
    }

    List<T> entries<T>(Map data, String field) {
      final list = data[field];
      if (list == null) return <T>[];
      final valid = list is List ? list.whereType<T>().toList() : <T>[];
      if (list is! List || valid.length != list.length) problems.add(field);
      return valid;
    }

    Map record(Object? value) {
      if (value is! Map || value['status'] is! String) return invalid('record');
      final data = value['data'];
      if (data == null) return value;
      if (data is! Map) return invalid('data');
      if (data['patch'] != null && data['patch'] is! Map) {
        return invalid('patch');
      }
      return {
        ...value,
        'data': {
          ...data,
          'groups': entries<Map>(data, 'groups'),
          'files': entries<String>(data, 'files'),
          'cover_checks': [
            for (final check in entries<Map>(data, 'cover_checks'))
              {
                ...check,
                'printed_titles': entries<String>(check, 'printed_titles'),
              },
          ],
        },
      };
    }

    final rows = <Map>[];
    for (final (index, row) in raw.indexed) {
      if (!grouped) {
        rows.add(record(row));
        continue;
      }
      if (row is! Map) {
        problems.add('item');
        rows.add({
          'key': 'invalid:$index',
          'name': '该条记录解析失败',
          'records': <Map>[],
        });
        continue;
      }
      final records = row['records'];
      rows.add({
        ...row,
        'key': row['key'] ?? 'index:$index',
        'records': switch (records) {
          null => const <Map>[],
          List values => values.map(record).toList(),
          _ => [invalid('records')],
        },
      });
    }

    final fields = problems.toList()..sort();
    final warning = fields.isEmpty ? null : '$jobId:${fields.join(',')}';
    if (warning != null && warning != _lastWarning) {
      logger.record(
        LogLevel.warning,
        'agent.results.invalid',
        '部分分析记录格式异常，已保留可读内容',
        module: 'agent',
        taskId: '$jobId',
        visibility: LogVisibility.management,
        fields: {'invalid_fields': fields},
      );
    }
    _lastWarning = warning;
    return rows;
  }
}
