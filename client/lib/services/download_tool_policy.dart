const minimumSevenZipVersion = 2602;

int? sevenZipVersion(String banner) {
  final match = RegExp(
    r"^7-Zip(?:\s+\([^\r\n)]*\))?\s+(\d{2})\.(\d{2})(?:\s|$)",
    multiLine: true,
  ).firstMatch(banner);
  if (match == null) return null;
  return int.parse(match.group(1)!) * 100 + int.parse(match.group(2)!);
}

bool isSupportedSevenZip(String banner) =>
    (sevenZipVersion(banner) ?? 0) >= minimumSevenZipVersion;

String sevenZipDownloadUrl({required bool windows, bool arm64 = false}) {
  final platform =
      windows ? "x64.exe" : "linux-${arm64 ? 'arm64' : 'x64'}.tar.xz";
  return "https://github.com/ip7z/7zip/releases/download/26.06/7z2606-$platform";
}

const aria2HttpOnlyArguments = <String>[
  "--no-conf=true",
  "--no-netrc=true",
  "--follow-torrent=false",
  "--follow-metalink=false",
  "--enable-rpc=false",
  "--enable-dht=false",
  "--enable-dht6=false",
  "--bt-enable-lpd=false",
];

class Aria2ProgressReader {
  int? connections;
  // With --human-readable=false, aria2 reports transferred bytes independently of sparse file length.
  static final _sample = RegExp(
    r'\[#[0-9a-fA-F]+ (\d+)B/(\d+)B(?:\(\d+%\))? CN:(\d+)[^\]\r\n]*? DL:(\d+)B(?: [^\]\r\n]*)?\]',
  );
  String _partial = '';

  ({int received, int total, int speed})? add(List<int> bytes) {
    final text = _partial + String.fromCharCodes(bytes);
    final start = text.lastIndexOf('[');
    _partial = start > text.lastIndexOf(']') && text.length - start < 512
        ? text.substring(start)
        : '';
    final matches = _sample.allMatches(text);
    if (matches.isEmpty) return null;
    final row = matches.last;
    final received = int.tryParse(row[1]!);
    final total = int.tryParse(row[2]!);
    connections = int.tryParse(row[3]!);
    final speed = int.tryParse(row[4]!);
    if (received == null || total == null || speed == null) return null;
    return (received: received, total: total, speed: speed);
  }
}
