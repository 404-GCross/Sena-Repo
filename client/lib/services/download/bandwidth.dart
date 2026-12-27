part of '../download_service.dart';

class _BandwidthChanged implements Exception {}

// One queue per task, so parallel ranges share the same byte allowance.
class _Bandwidth {
  final _clock = Stopwatch()..start();
  final _queue = <({Completer<void> done, int bytes})>[];
  double _credit = 0;
  int _last = 0;
  bool get waiting => _queue.isNotEmpty;

  Future<void> consume(int bytes, int Function() rate) {
    if (rate() <= 0) return Future.value();
    final done = Completer<void>();
    _queue.add((done: done, bytes: bytes));
    if (_queue.length == 1) _drain(rate);
    return done.future;
  }

  void _drain(int Function() rate) {
    final now = _clock.elapsedMicroseconds;
    final limit = rate();
    final delta = (now - _last).clamp(0, 100000);
    _last = now;
    _credit += delta * limit / 1000000;
    while (_queue.isNotEmpty && (limit <= 0 || _credit >= _queue.first.bytes)) {
      final item = _queue.removeAt(0);
      _credit = limit <= 0 ? 0 : _credit - item.bytes;
      item.done.complete();
    }
    if (_queue.isNotEmpty) {
      final ms = ((_queue.first.bytes - _credit) * 1000 / limit).ceil().clamp(1, 100);
      Timer(Duration(milliseconds: ms), () => _drain(rate));
    }
  }
}

extension _TransferRate on DownloadService {
  int get _transferBudget {
    final total = (_downloadSpeedLimitKbps ?? 0) * 1024;
    return total == 0 ? 0 : max(1, total ~/ max(1, _transfers.length + (_updatingClient ? 1 : 0)));
  }

  Future<void> _throttleDownload(DownloadTask task, int bytes) async {
    if (_transferBudget == 0) return;
    await task._bandwidth.consume(bytes, () => _stopped(task) ? 0 : _transferBudget);
    task._lastData = DateTime.now();
  }
}
