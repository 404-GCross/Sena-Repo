import "dart:convert";
import "dart:typed_data";

/// Calculate the Steam grid appid for non-Steam games.
/// Fallback only. The shortcut writer returns the current 32-bit appid used
/// for grid images plus a separate 64-bit launch id for steam://rungameid.
int gridAppId(String appname, String exe) {
  // Steam shortcut hash input is quoted Exe followed by AppName.
  return _makeAppid(appname, exe);
}

int _makeAppid(String appname, String exe) {
  final bytes = utf8.encode('"$exe"$appname');
  final crc = _crc32(Uint8List.fromList(bytes));
  return (crc | 0x80000000);
}


// Simple CRC32 implementation (matches zlib/Steam behavior)
int _crc32(Uint8List data) {
  int crc = 0xFFFFFFFF;
  for (final byte in data) {
    crc ^= byte;
    for (int i = 0; i < 8; i++) {
      if ((crc & 1) != 0) {
        crc = (crc >> 1) ^ 0xEDB88320;
      } else {
        crc >>= 1;
      }
    }
  }
  return crc ^ 0xFFFFFFFF;
}
