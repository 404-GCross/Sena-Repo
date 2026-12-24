part of '../game_edit_screen.dart';

extension _Media on _GameEditScreenState {
  String _imageExtFrom(String url, String? contentType) {
    final type = (contentType ?? "").toLowerCase();
    if (type.contains("png")) return ".png";
    if (type.contains("webp")) return ".webp";
    if (type.contains("gif")) return ".gif";
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? "";
    for (final ext in [".jpg", ".jpeg", ".png", ".webp", ".gif"]) {
      if (path.endsWith(ext)) return ext;
    }
    return ".jpg";
  }

  Future<void> _promptImageUrl({required bool cover}) async {
    final ctrl = TextEditingController();
    final url = await showAppDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(cover ? "封面 URL" : "背景 URL"),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: "图片 URL",
            hintText: "https://example.com/image.jpg",
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text("取消")),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text("下载"),
          ),
        ],
      ),
    );
    if (!mounted || url == null || url.isEmpty) return;
    await _stageImageFromUrl(url, cover: cover);
  }

  Future<void> _stageImageFromUrl(String url, {required bool cover}) async {
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != "http" && uri.scheme != "https")) {
      await _showError("请输入 http 或 https 图片链接");
      return;
    }
    _showLoadingDialog();
    try {
      final resp = await http.get(uri).timeout(const Duration(seconds: 30));
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw Exception("HTTP ${resp.statusCode}");
      }
      final contentType = resp.headers["content-type"] ?? "";
      if (contentType.isNotEmpty && !contentType.toLowerCase().startsWith("image/")) {
        throw Exception("链接返回的不是图片");
      }
      if (resp.bodyBytes.length > 20 * 1024 * 1024) {
        throw Exception("图片不能超过 20 MB");
      }
      final dir = await getTemporaryDirectory();
      if (!mounted) return;
      final ext = _imageExtFrom(url, contentType);
      await (cover ? _pendingCover : _pendingBackground).stage(dir, ext, resp.bodyBytes);
      _update(() {});
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (mounted) Navigator.pop(context);
      await _showError('图片下载失败: $error');
    }
  }

  Future<void> _uploadLocalImage(String path, {required bool cover}) async {
    final endpoint = cover ? "cover" : "background";
    final field = cover ? "cover_path" : "bg_path";
    final request = http.MultipartRequest(
      "POST",
      Uri.parse("$_baseUrl/api/games/${widget.game.id}/$endpoint/upload"),
    );
    _authHeaders.forEach((k, v) => request.headers[k] = v);
    request.files.add(await http.MultipartFile.fromPath("file", path));
    final streamed = await http.sendMultipart(request, label: "image upload");
    final text = await streamed.stream.bytesToString();
    if (streamed.statusCode != 200) {
      throw Exception("图片上传失败 (${streamed.statusCode}): $text");
    }
    final data = jsonDecode(text) as Map<String, dynamic>;
    final value = data[field]?.toString();
    if (value == null || value.isEmpty) throw Exception('服务器未返回图片路径');
    if (!mounted) return;
    await (cover ? _pendingCover : _pendingBackground).clear();
    _update(() {
      if (cover) {
        _coverPath = value;
        _coverVersion++;
      } else {
        _bgUrl.text = value;
        _bgVersion++;
      }
    });
  }

  Future<void> _pickLocalImage({required bool cover}) async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        allowMultiple: false,
      );
      if (result == null || result.files.isEmpty || !mounted) return;
      final path = result.files.first.path;
      if (path == null) return;
      _showLoadingDialog();
      try {
        await _uploadLocalImage(path, cover: cover);
      } finally {
        if (mounted) Navigator.pop(context);
      }
      await _showMsg(cover ? '封面上传成功' : '大图上传成功');
    } catch (error) {
      await _showError('上传失败: $error');
    }
  }
}
