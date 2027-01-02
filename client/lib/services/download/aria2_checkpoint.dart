import 'dart:math';
import 'dart:typed_data';

typedef MissingRange = ({int start, int end});

const maxAriaCheckpointBytes = 1024 * 1024;

// aria2 1.37 DefaultBtProgressInfoFile v1: big-endian HTTP piece map followed
// by the 16 KiB block maps of in-flight pieces. Ranges here are half-open.
List<MissingRange>? aria2MissingRanges(
  Uint8List bytes, {
  required int total,
  required int fileLength,
  int confirmedPrefix = 0,
}) {
  const piece = 1024 * 1024;
  const block = 16 * 1024;
  if (bytes.length < 38 ||
      bytes.length > maxAriaCheckpointBytes ||
      total <= 0 ||
      fileLength < confirmedPrefix ||
      confirmedPrefix < 0 ||
      fileLength > total) {
    return null;
  }
  final data = ByteData.sublistView(bytes);
  if (data.getUint16(0) != 1 ||
      data.getUint32(2) != 0 ||
      data.getUint32(6) != 0 ||
      data.getUint32(10) != piece ||
      data.getUint64(14) != total ||
      data.getUint64(22) != 0) {
    return null;
  }
  final count = (total + piece - 1) ~/ piece;
  final size = data.getUint32(30);
  if (count > 1 << 20 || size != (count + 7) ~/ 8 || 38 + size > bytes.length) return null;
  bool set(int offset, int index) => bytes[offset + (index >> 3)] & (0x80 >> (index & 7)) != 0;
  bool padded(int offset, int length) =>
      length % 8 == 0 || bytes[offset + (length >> 3)] & (0xff >> (length % 8)) == 0;
  if (!padded(34, count)) return null;

  final partial = <int, int>{};
  final inFlight = data.getUint32(34 + size);
  if (inFlight > min(count, 1024)) return null;
  var pos = 38 + size;
  for (var i = 0; i < inFlight; i++) {
    if (pos + 12 > bytes.length) return null;
    final index = data.getUint32(pos);
    final length = data.getUint32(pos + 4);
    final mapSize = data.getUint32(pos + 8);
    pos += 12;
    if (index >= count ||
        partial.containsKey(index) ||
        set(34, index) ||
        length != min(piece, total - index * piece)) {
      return null;
    }
    final blocks = (length + block - 1) ~/ block;
    if (mapSize != (blocks + 7) ~/ 8 || pos + mapSize > bytes.length || !padded(pos, blocks)) {
      return null;
    }
    partial[index] = pos;
    pos += mapSize;
  }
  if (pos != bytes.length) return null;

  final gaps = <MissingRange>[];
  var cursor = confirmedPrefix;
  bool keep(int start, int end) {
    if (end > fileLength || gaps.length >= 4096) return false;
    if (cursor < start) gaps.add((start: cursor, end: start));
    cursor = max(cursor, end);
    return true;
  }

  for (var i = 0; i < count; i++) {
    final start = i * piece;
    final end = min(start + piece, total);
    if (set(34, i)) {
      if (!keep(start, end)) return null;
    } else if (partial[i] case final offset?) {
      for (var j = 0; start + j * block < end; j++) {
        final left = start + j * block;
        if (set(offset, j) && !keep(left, min(end, left + block))) return null;
      }
    }
  }
  if (cursor < total) gaps.add((start: cursor, end: total));
  return gaps;
}
