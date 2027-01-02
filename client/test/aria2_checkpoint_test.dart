import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sena_repo/services/download/aria2_checkpoint.dart';

const mib = 1024 * 1024;
const block = 16 * 1024;
const total = 3 * mib + 123;

Uint8List checkpoint() {
  final data = ByteData(59)
    ..setUint16(0, 1)
    ..setUint32(10, mib)
    ..setUint64(14, total)
    ..setUint32(30, 1)
    ..setUint8(34, 0x50)
    ..setUint32(35, 1)
    ..setUint32(39, 2)
    ..setUint32(43, mib)
    ..setUint32(47, 8)
    ..setUint8(51, 0xd0);
  return data.buffer.asUint8List();
}

void main() {
  test('an aria2 sparse file may already have its full length but still contain holes', () {
    expect(aria2MissingRanges(checkpoint(), total: total, fileLength: total), [
      (start: 0, end: mib),
      (start: 2 * mib + 2 * block, end: 2 * mib + 3 * block),
      (start: 2 * mib + 4 * block, end: 3 * mib),
    ]);
    expect(
      aria2MissingRanges(
        checkpoint(),
        total: total,
        fileLength: total,
        confirmedPrefix: 2 * mib + 3 * block,
      ),
      [(start: 2 * mib + 4 * block, end: 3 * mib)],
    );
  });

  test('invalid, truncated, torrent or conflicting state must never authorize resumption', () {
    final ok = checkpoint();
    for (var n = 0; n < ok.length; n++) {
      expect(aria2MissingRanges(ok.sublist(0, n), total: total, fileLength: total), isNull);
    }
    for (final index in [1, 5, 9, 13, 21, 29, 33, 34, 38, 42, 46, 50]) {
      final invalid = checkpoint();
      invalid[index] ^= 1;
      expect(
        aria2MissingRanges(invalid, total: total, fileLength: total),
        isNull,
        reason: 'at $index',
      );
    }
    expect(aria2MissingRanges(ok, total: total, fileLength: total - 1), isNull);
    expect(
      aria2MissingRanges(ok, total: total, fileLength: total, confirmedPrefix: total + 1),
      isNull,
    );
    expect(aria2MissingRanges(ok, total: total, fileLength: total, confirmedPrefix: -1), isNull);
  });
}
