/// Game data models matching the server API responses.
library;

class GameVersion {
  final int id;
  final String platform;
  final String filename;
  final String filePath;
  final int fileSize;
  final String sourceType;
  final int? sourceId;
  final String? sourcePath;
  final String? libraryRelativePath;
  final String? extractPassword;

  GameVersion({
    required this.id,
    required this.platform,
    required this.filename,
    required this.filePath,
    required this.fileSize,
    this.sourceType = "local",
    this.sourceId,
    this.sourcePath,
    this.libraryRelativePath,
    this.extractPassword,
  });

  factory GameVersion.fromJson(Map<String, dynamic> json) {
    return GameVersion(
      id: json["id"] ?? 0,
      platform: json["platform"] ?? "",
      filename: json["filename"] ?? "",
      filePath: json["file_path"] ?? "",
      fileSize: json["file_size"] ?? 0,
      sourceType: json["source_type"] ?? "local",
      sourceId: json["source_id"],
      sourcePath: json["source_path"],
      libraryRelativePath: json['library_relative_path'] as String?,
      extractPassword: json["extract_password"],
    );
  }
}

class Tag {
  final int id;
  final String name;
  final String color;
  final String source;
  final double weight;
  final bool isSpoiler;

  Tag({
    required this.id,
    required this.name,
    required this.color,
    this.source = "",
    this.weight = 0,
    this.isSpoiler = false,
  });

  factory Tag.fromJson(Map<String, dynamic> json) {
    return Tag(
      id: json["id"] ?? 0,
      name: json["name"] ?? "",
      color: json["color"] ?? "#3B82F6",
      source: json["source"]?.toString() ?? "",
      weight: _readDouble(json["weight"] ?? json["rating"]),
      isSpoiler: _readBool(json["is_spoiler"] ?? json["spoiler"]),
    );
  }

  static double _readDouble(dynamic value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value) ?? 0;
    return 0;
  }

  static bool _readBool(dynamic value) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final normalized = value.trim().toLowerCase();
      return normalized == "true" || normalized == "1" || normalized == "yes";
    }
    return false;
  }
}

class GameSummary {
  final int id;
  final String name;
  final String? companyName;
  final String? developer;
  final String? alias;
  final String folderPath;
  final String entrySource;
  final String? coverPath;
  final String? coverRevision;
  final bool isNsfw;
  final String platformSummary;
  final List<String> tagNames;
  final String importedAt;
  final int length;
  final int lengthMinutes;
  final bool metadataLocked;

  GameSummary({
    required this.id,
    required this.name,
    this.companyName,
    this.developer,
    this.alias,
    required this.folderPath,
    this.entrySource = "library",
    this.coverPath,
    this.coverRevision,
    this.isNsfw = false,
    required this.platformSummary,
    required this.tagNames,
    required this.importedAt,
    this.length = 0,
    this.lengthMinutes = 0,
    this.metadataLocked = false,
  });

  factory GameSummary.fromJson(Map<String, dynamic> json) {
    return GameSummary(
      id: json["id"] ?? 0,
      name: json["name"] ?? "",
      companyName: json["company_name"],
      developer: json["developer"],
      alias: json["alias"],
      folderPath: json["folder_path"] ?? "",
      entrySource: json["entry_source"]?.toString() ?? "library",
      coverPath: json["cover_path"],
      coverRevision: json["cover_revision"] as String?,
      isNsfw: json["is_nsfw"] == true,
      platformSummary: json["platform_summary"] ?? "",
      tagNames: List<String>.from(json["tag_names"] ?? []),
      importedAt: json["imported_at"] ?? "",
      length: json["length"] ?? 0,
      lengthMinutes: json["length_minutes"] ?? 0,
      metadataLocked: json["metadata_locked"] == true,
    );
  }
}

class GameDetail {
  final int id;
  final String name;
  final String? companyName;
  final int rootId;
  final String folderPath;
  final String entrySource;
  final String? coverPath;
  final String? bgPath;
  final bool isNsfw;
  final bool nsfwManual;
  final String? developer;
  final String? alias;
  final String? description;
  final String? releaseDate;
  final String? vndbId;
  final String? steamId;
  final String? bangumiId;
  final String? hikarinagiId;
  final String? nextmoeId;
  final int length;
  final int lengthMinutes;
  final bool metadataLocked;
  final bool nameLocked;
  final bool isDeleted;
  final String importedAt;
  final String updatedAt;
  final List<GameVersion> versions;
  final List<Tag> tags;

  GameDetail({
    required this.id,
    required this.name,
    this.companyName,
    required this.rootId,
    required this.folderPath,
    this.entrySource = "library",
    this.coverPath,
    this.bgPath,
    this.isNsfw = false,
    this.nsfwManual = false,
    this.developer,
    this.alias,
    this.description,
    this.releaseDate,
    this.vndbId,
    this.steamId,
    this.bangumiId,
    this.hikarinagiId,
    this.nextmoeId,
    this.length = 0,
    this.lengthMinutes = 0,
    this.metadataLocked = false,
    this.nameLocked = false,
    required this.isDeleted,
    required this.importedAt,
    required this.updatedAt,
    required this.versions,
    required this.tags,
  });

  factory GameDetail.fromJson(Map<String, dynamic> json) {
    return GameDetail(
      id: json["id"] ?? 0,
      name: json["name"] ?? "",
      companyName: json["company_name"],
      rootId: json["root_id"] ?? 0,
      folderPath: json["folder_path"] ?? "",
      entrySource: json["entry_source"]?.toString() ?? "library",
      coverPath: json["cover_path"],
      bgPath: json["bg_path"],
      isNsfw: json["is_nsfw"] == true,
      nsfwManual: json["nsfw_manual"] == true,
      developer: json["developer"],
      alias: json["alias"],
      description: json["description"],
      releaseDate: json["release_date"],
      vndbId: json["vndb_id"],
      steamId: json["steam_id"],
      bangumiId: json["bangumi_id"],
      hikarinagiId: json["hikarinagi_id"],
      nextmoeId: json["nextmoe_id"],
      length: json["length"] ?? 0,
      lengthMinutes: json["length_minutes"] ?? 0,
      metadataLocked: json["metadata_locked"] == true,
      nameLocked: json["name_locked"] == true,
      isDeleted: json["is_deleted"] ?? false,
      importedAt: json["imported_at"] ?? "",
      updatedAt: json["updated_at"] ?? "",
      versions: (json["versions"] as List<dynamic>?)
              ?.map((v) => GameVersion.fromJson(v as Map<String, dynamic>))
              .toList() ??
          [],
      tags: (json["tags"] as List<dynamic>?)
              ?.map((t) => Tag.fromJson(t as Map<String, dynamic>))
              .toList() ??
          [],
    );
  }
}

class PlatformCategoryRule {
  final int id;
  final String kind;
  final String pattern;
  final int sortOrder;

  PlatformCategoryRule({
    required this.id,
    required this.kind,
    required this.pattern,
    this.sortOrder = 0,
  });

  factory PlatformCategoryRule.fromJson(Map<String, dynamic> json) {
    return PlatformCategoryRule(
      id: json["id"] ?? 0,
      kind: json["kind"]?.toString() ?? "keyword",
      pattern: json["pattern"]?.toString() ?? "",
      sortOrder: json["sort_order"] ?? 0,
    );
  }
}

class PlatformCategory {
  final int id;
  final String name;
  final int sortOrder;
  final bool isSystem;
  final int versionCount;
  final List<PlatformCategoryRule> rules;

  PlatformCategory({
    required this.id,
    required this.name,
    this.sortOrder = 0,
    this.isSystem = false,
    this.versionCount = 0,
    this.rules = const [],
  });

  factory PlatformCategory.fromJson(Map<String, dynamic> json) {
    return PlatformCategory(
      id: json["id"] ?? 0,
      name: json["name"]?.toString() ?? "",
      sortOrder: json["sort_order"] ?? 0,
      isSystem: json["is_system"] == true,
      versionCount: json["version_count"] ?? 0,
      rules: (json["rules"] as List<dynamic>? ?? [])
          .map((item) =>
              PlatformCategoryRule.fromJson(item as Map<String, dynamic>))
          .toList(),
    );
  }
}
