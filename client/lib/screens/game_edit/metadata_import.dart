part of '../game_edit_screen.dart';

extension _MetadataImport on _GameEditScreenState {
  String _formatLengthValue() => _formatDuration(_lengthMinutes, _lengthCategory);

  String _formatDuration(int minutes, int category) {
    if (minutes > 0) {
      final h = minutes ~/ 60;
      final m = minutes % 60;
      if (h > 0 && m > 0) return "$h 小时 $m 分";
      if (h > 0) return "$h 小时";
      return "$m 分";
    }
    switch (category) {
      case 1:
        return "很短 (< 2h)";
      case 2:
        return "短 (2–10h)";
      case 3:
        return "中等 (10–30h)";
      case 4:
        return "长 (30–50h)";
      case 5:
        return "很长 (> 50h)";
      default:
        return "未设置";
    }
  }

  void _clearLengthMetadata() {
    _update(() {
      _lengthMinutes = 0;
      _lengthCategory = 0;
    });
    _showMsg("已清除平均时长");
  }

  /// Fetch the detail blocks (covers, screenshots, playtime) of the picked
  /// NextMoe work while the search dialog shows its progress state.
  Future<Map<String, dynamic>> _prepareNextmoeResult(
    Map<String, dynamic> result,
    Future<void> abort,
  ) async {
    final workId = (result["source_id"] ?? "").toString();
    if (workId.isEmpty) return result;
    final rows = await context.read<GameProvider>().api.searchMetadataCandidates(
      source: 'nextmoe', query: workId, abortTrigger: abort,
    );
    if (rows.length != 1 || rows.single['source_id']?.toString() != workId) {
      throw const ApiResponseException('作品编号已变更或详情不可用，请重新搜索');
    }
    return rows.single;
  }

  Future<void> _downloadMetadata() async {
    if (_readingScraperMode) return;
    final api = context.read<GameProvider>().api;
    final scope = api.sessionScope;
    _update(() => _readingScraperMode = true);
    final mode = await readScraperSources(context, api);
    if (!mounted) return;
    _update(() => _readingScraperMode = false);
    if (mode == null || scope != api.sessionScope || _locked) return;
    final sources = mode.choices;
    final src = sources.length == 1
        ? sources.keys.first
        : await showAppDialog<String>(
            context: context,
            builder: (ctx) => _MetadataSourceDialog(sources: sources),
          );
    if (src == null || !mounted || scope != api.sessionScope) return;

    final boundId = switch (src) {
      'vndb_kana' => _vndb.text,
      'bangumi' => _bgm.text,
      'steam' => _steam.text,
      'hikarinagi' => _hikarinagi.text,
      'nextmoe' => _nextmoe.text,
      _ => '',
    };
    final picked = await showAppDialog<Object?>(
      context: context,
      builder: (ctx) => _MetadataSearchDialog(
        sourceKey: src,
        sourceName: sources[src] ?? src,
        initialQuery: boundId.trim().isEmpty ? _name.text : boundId.trim(),
        onSearch: (query, abort) {
          if (scope != api.sessionScope) throw const ApiResponseException('连接已变更，请重新打开编辑器');
          return api.searchMetadataCandidates(source: src, query: query, abortTrigger: abort);
        },
        onPick: src == 'nextmoe' ? (item, abort) {
          if (scope != api.sessionScope) throw const ApiResponseException('连接已变更，请重新打开编辑器');
          return _prepareNextmoeResult(item, abort);
        } : null,
      ),
    );
    if (!mounted || scope != api.sessionScope) return;
    if (picked == "retry") {
      await _downloadMetadata();
      return;
    }
    if (picked == null || !mounted) return;
    var r = picked as Map<String, dynamic>;

    // Step 2.4: Sources that carry several covers (NextMoe, Hikarinagi) let
    // the user pick which one to apply.
    final coverCandidates =
        (r["covers"] as List<dynamic>?)?.cast<String>() ?? [];
    if (coverCandidates.length > 1) {
      final pickedCover = await _pickCoverImage(
        coverCandidates,
        sourceName: sources[src] ?? src,
      );
      if (!mounted || scope != api.sessionScope) return;
      if (pickedCover != null) {
        r["cover_url"] = pickedCover;
      }
    }

    // Step 2.5: If multiple screenshots, let user pick hero image.
    final screenshots =
        (r["screenshots"] as List<dynamic>?)?.cast<String>() ?? [];
    if (screenshots.length > 1) {
      final pickedHero = await _pickHeroImage(
        screenshots,
        sourceName: sources[src] ?? src,
      );
      if (!mounted || scope != api.sessionScope) return;
      if (pickedHero != null) {
        r["hero_url"] = pickedHero;
      }
    }

    // Step 3: Per-field comparison. Images load inside the dialog, so no
    // separate preload window interrupts the flow.
    final coverUrl = (r["cover_url"] ?? "").toString();
    final newTags = _metadataTagNames(r);
    final incomingTags = newTags.isEmpty ? <String>[] : _normalizeTagNames([
      for (final tag in widget.game.tags)
        if (tag.source != src && !(src == 'vndb_kana' && tag.source == 'vndb')) tag.name,
      if (_tagsDirty && _tagSource == 'user') ..._tagNames,
      ...newTags,
    ]);
    final minutes = (r['length_minutes'] as num?)?.toInt() ?? 0;
    final category = (r['length'] as num?)?.toInt() ?? 0;
    final hasDuration = minutes > 0 || category > 0;
    bool? scrapedNsfw;
    final nsfwRaw = r["is_nsfw"];
    if (nsfwRaw is bool) {
      scrapedNsfw = nsfwRaw;
    } else if (nsfwRaw is num) {
      scrapedNsfw = nsfwRaw != 0;
    } else if (nsfwRaw is String && nsfwRaw.trim().isNotEmpty) {
      final normalized = nsfwRaw.trim().toLowerCase();
      if (["true", "1", "yes", "y"].contains(normalized)) {
        scrapedNsfw = true;
      } else if (["false", "0", "no", "n"].contains(normalized)) {
        scrapedNsfw = false;
      }
    }
    final currentFields = {
      "名称": _name.text,
      '别名': _alias.text,
      if (hasDuration) '平均时长': _formatLengthValue(),
      "开发商": _dev.text,
      "日期": _date.text,
      "简介": _desc.text,
      if (scrapedNsfw != null) "NSFW": _isNsfw ? "是" : "否",
    };
    final incoming = {
      "名称": (r["title"] ?? "").toString(),
      '别名': (r['alias'] ?? '').toString().trim(),
      if (hasDuration) '平均时长': _formatDuration(minutes, category),
      "开发商": (r["developer"] ?? "").toString(),
      "日期": (r["release_date"] ?? "").toString(),
      "简介": (r["description"] ?? "").toString(),
      if (scrapedNsfw != null) "NSFW": scrapedNsfw == true ? "是" : "否",
    };
    final sourceIdLabel = _metadataSourceIdLabel(src);
    final sourceId = (r["source_id"] ?? "").toString().trim();
    final sourceFields = {
      "vndb_kana": _vndb,
      "bangumi": _bgm,
      "steam": _steam,
      "hikarinagi": _hikarinagi,
      "nextmoe": _nextmoe,
    };
    if (sourceIdLabel != null && sourceId.isNotEmpty) {
      currentFields[sourceIdLabel] = sourceFields[src]?.text.trim() ?? "";
      incoming[sourceIdLabel] = sourceId;
    }
    // Aggregated sources (NextMoe) also carry anchors on other platforms.
    final externalIds = _metadataExternalIds(r);
    final externalIdTargets = <String, TextEditingController>{
      "vndb": _vndb,
      "bangumi": _bgm,
      "steam": _steam,
    };
    externalIds.forEach((key, value) {
      final label = _metadataSourceIdLabel(key);
      final target = externalIdTargets[key];
      if (label == null || target == null) return;
      currentFields[label] = target.text.trim();
      incoming[label] = value;
    });
    final heroUrl = (r["hero_url"] ?? "").toString();
    final hasCoverDiff = coverUrl.isNotEmpty;
    final hasHeroDiff = heroUrl.isNotEmpty && heroUrl != _bgUrl.text;
    final currentTags = List<String>.from(_tagNames);
    // Build initial selection state (outside StatefulBuilder so it persists across rebuilds)
    final useSearch = <String, bool>{};
    for (final f in currentFields.keys) {
      useSearch[f] = incoming[f]!.isNotEmpty && incoming[f] != currentFields[f];
    }
    useSearch["标签"] = incomingTags.isNotEmpty && !_metadataTagsEqual(currentTags, incomingTags);
    useSearch["封面"] = hasCoverDiff;
    useSearch["背景"] = hasHeroDiff;
    // NSFW changes how covers are shown, so it needs an explicit opt-in
    // instead of riding along with the other preselected fields.
    useSearch["NSFW"] = false;

    final currentCoverUrl = _coverPath != null
        ? "$_baseUrl/api/files/covers${_coverPath!}?v=$_coverVersion"
        : "";
    final currentHeroUrl = _bgUrl.text.isEmpty
        ? ""
        : _bgUrl.text.startsWith("http")
            ? _bgUrl.text
            : "$_baseUrl/api/files/backgrounds/${_bgUrl.text.split("/").last}?v=$_bgVersion";

    final confirmed = await showAppDialog<Map<String, bool>?>(
      context: context,
      builder: (ctx) => _MetadataApplyDialog(
        sourceName: sources[src] ?? src,
        currentFields: currentFields,
        incomingFields: incoming,
        currentTags: currentTags,
        incomingTags: incomingTags,
        initialSelection: useSearch,
        imageComparisons: [
          if (hasCoverDiff)
            _MetadataApplyImage(
              key: "封面",
              title: "封面",
              currentLabel: "当前封面",
              sourceLabel: "${sources[src] ?? src} 封面",
              currentUrl: currentCoverUrl,
              sourceUrl: coverUrl,
              currentHeaders: mediaHeadersFor(currentCoverUrl),
              aspectRatio: 3 / 4,
              icon: Icons.image_outlined,
            ),
          if (hasHeroDiff)
            _MetadataApplyImage(
              key: "背景",
              title: "背景",
              currentLabel: "当前背景",
              sourceLabel: "${sources[src] ?? src} 背景",
              currentUrl: currentHeroUrl,
              sourceUrl: heroUrl,
              currentHeaders: mediaHeadersFor(currentHeroUrl),
              aspectRatio: 16 / 9,
              icon: Icons.wallpaper_outlined,
            ),
        ],
      ),
    );
    if (confirmed == null || !mounted || scope != api.sessionScope || _locked) return;

    final apply = confirmed;
    _update(() {
      if (apply["名称"] == true) _name.text = incoming["名称"]!;
      if (apply['别名'] == true) _alias.text = incoming['别名']!;
      if (apply["开发商"] == true) _dev.text = incoming["开发商"]!;
      if (apply["日期"] == true) _date.text = incoming["日期"]!;
      if (apply["简介"] == true) _desc.text = incoming["简介"]!;
      if (apply["标签"] == true && incomingTags.isNotEmpty) {
        _tagNames = _normalizeTagNames(incomingTags);
        _tagsDirty = true;
        if (_tagSource != 'user') _tagSource = src;
      }
      if (apply["NSFW"] == true && scrapedNsfw != null) {
        _isNsfw = scrapedNsfw == true;
        _nsfwManual = true;
        _nsfwDirty = true;
        _nsfwPolicyDirty = true;
      }
      if (apply['平均时长'] == true && hasDuration) {
        _lengthMinutes = minutes;
        _lengthCategory = category;
      }
      if (sourceIdLabel != null &&
          apply[sourceIdLabel] == true &&
          sourceId.isNotEmpty &&
          sourceFields.containsKey(src)) {
        sourceFields[src]!.text = sourceId;
      }
      externalIds.forEach((key, value) {
        final label = _metadataSourceIdLabel(key);
        final target = externalIdTargets[key];
        if (label == null || target == null) return;
        if (apply[label] == true) target.text = value;
      });
    });
    if (apply["背景"] == true && heroUrl.isNotEmpty) {
      await _stageImageFromUrl(heroUrl, cover: false);
    }
    if (mounted && apply["封面"] == true && coverUrl.isNotEmpty) {
      await _stageImageFromUrl(coverUrl, cover: true);
    }
    if (mounted) _update(() {});
    // Don't auto-save — user may want to edit further before committing
  }

  Future<String?> _pickHeroImage(
    List<String> screenshots, {
    required String sourceName,
  }) {
    final isCompact = MediaQuery.sizeOf(context).width < 600;
    if (isCompact) {
      return showModalBottomSheet<String>(
        context: context,
        sheetAnimationStyle: AppMotion.sheet(context),
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (ctx) => _HeroBackgroundPickerSheet(
          screenshots: screenshots,
          sourceName: sourceName,
        ),
      );
    }
    return showAppDialog<String>(
      context: context,
      builder: (ctx) => _HeroBackgroundPickerDialog(
        screenshots: screenshots,
        sourceName: sourceName,
      ),
    );
  }

  Future<String?> _pickCoverImage(
    List<String> covers, {
    required String sourceName,
  }) {
    final isCompact = MediaQuery.sizeOf(context).width < 600;
    if (isCompact) {
      return showModalBottomSheet<String>(
        context: context,
        sheetAnimationStyle: AppMotion.sheet(context),
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (ctx) => _CoverPickerSheet(
          covers: covers,
          sourceName: sourceName,
        ),
      );
    }
    return showAppDialog<String>(
      context: context,
      builder: (ctx) => _CoverPickerDialog(
        covers: covers,
        sourceName: sourceName,
      ),
    );
  }
}
