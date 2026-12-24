part of '../settings_screen.dart';

class _UserManagePage extends StatefulWidget {
  final ApiClient api;
  const _UserManagePage({required this.api});
  @override
  State<_UserManagePage> createState() => _UserManagePageState();
}

class _UserManagePageState extends State<_UserManagePage> {
  List<Map<String, dynamic>> _users = [];
  String? _usersError;
  bool _loading = true;
  int _currentUserId = 0;
  String _currentRole = "user";

  Future<Map<String, String>> get _authHeaders async {
    final origin = widget.api.baseUrl;
    await ApiClient.restoreToken();
    final token = tokenForServer(origin) ?? "";
    final headers = {"Content-Type": "application/json"};
    if (token.isNotEmpty) {
      headers["Authorization"] = "Bearer $token";
    }
    return headers;
  }

  @override
  void initState() {
    super.initState();
    _loadCurrentUser();
    _loadUsers();
  }

  Future<void> _loadCurrentUser() async {
    final prefs = await SharedPreferences.getInstance();
    _currentRole = prefs.getString("role") ?? "user";
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/auth/profile/me"),
        headers: await _authHeaders,
      );
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        if (mounted) {
          setState(() {
            _currentUserId = data["id"] ?? 0;
            _currentRole = data["role"]?.toString() ?? _currentRole;
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _loadUsers() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _usersError = null;
      });
    }
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/auth/users"),
        headers: await _authHeaders,
      );
      if (resp.statusCode == 200) {
        if (mounted) {
          setState(() {
            _users =
                (jsonDecode(resp.body) as List).cast<Map<String, dynamic>>();
          });
        }
      } else if (mounted) {
        setState(() {
          _users = [];
          _usersError = resp.statusCode == 401
              ? "登录已失效，请重新登录"
              : "加载失败（HTTP ${resp.statusCode}）";
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _users = [];
          _usersError = "加载失败: $e";
        });
      }
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _setRole(Map<String, dynamic> u, String newRole) async {
    String actionLabel;
    String confirmMsg;
    switch (newRole) {
      case "admin":
        actionLabel = "设为管理员";
        confirmMsg = "确定将「${u["username"]}」设为管理员吗？";
        break;
      default:
        actionLabel = "取消管理员";
        confirmMsg = "确定取消「${u["username"]}」的管理员权限吗？";
    }
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(actionLabel),
        content: Text(confirmMsg),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text("取消")),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(actionLabel)),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      final resp = await http.put(
        Uri.parse("${widget.api.baseUrl}/api/auth/users/${u["id"]}"),
        headers: await _authHeaders,
        body: jsonEncode({"role": newRole}),
      );
      if (resp.statusCode == 200) {
        await _loadCurrentUser();
        _loadUsers();
        if (mounted) _toast(context, "$actionLabel 成功");
      } else {
        final data = jsonDecode(resp.body);
        if (mounted) _toast(context, data["detail"] ?? "操作失败");
      }
    } catch (_) {
      if (mounted) _toast(context, "操作失败");
    }
  }

  Future<void> _editUser(Map<String, dynamic> u) async {
    final bindings = (u["oauth_bindings"] as List? ?? []).whereType<Map>();
    final hikarinagi =
        bindings.where((b) => b["provider"] == "hikarinagi").firstOrNull;
    final originalHikarinagiId = hikarinagi?["user_id"];
    final hikarinagiIdCtrl =
        TextEditingController(text: originalHikarinagiId?.toString() ?? "");
    var clearHikarinagi = false;
    final nameCtrl = TextEditingController(text: u["username"] ?? "");
    final passCtrl = TextEditingController();
    final nextmoeIdCtrl = TextEditingController(
      text: u["oauth_user_id"]?.toString() ?? "",
    );
    final result = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("编辑用户"),
        content: SingleChildScrollView(
            child: SizedBox(
                width: 420,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: nameCtrl,
                      decoration: const InputDecoration(
                          labelText: "用户名", isDense: true),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: passCtrl,
                      obscureText: true,
                      decoration: const InputDecoration(
                          labelText: "新密码（留空不修改）", isDense: true),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: nextmoeIdCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: "NextMoe 用户 ID",
                        helperText: "留空则解除现有绑定；修改后需重新登录完成绑定",
                        helperMaxLines: 3,
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: hikarinagiIdCtrl,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: "Hikarinagi 用户 ID（可选）",
                        helperText: hikarinagi?["bound"] == true &&
                                originalHikarinagiId == null
                            ? "已绑定，重新授权后补全 ID；留空保留现有绑定"
                            : "修改后需重新授权；留空保留现有绑定",
                        helperMaxLines: 3,
                        isDense: true,
                      ),
                    ),
                    if (hikarinagi != null)
                      StatefulBuilder(
                          builder: (context, update) => CheckboxListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text("解除 Hikarinagi 绑定"),
                                value: clearHikarinagi,
                                onChanged: (value) => update(
                                    () => clearHikarinagi = value == true),
                              )),
                  ],
                ))),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text("取消")),
          FilledButton(
            onPressed: () {
              if (nameCtrl.text.trim().isEmpty) return;
              final id = hikarinagiIdCtrl.text.trim();
              if (!clearHikarinagi &&
                  id.isNotEmpty &&
                  (int.tryParse(id) == null || int.parse(id) <= 0)) {
                _toast(context, "Hikarinagi 用户 ID 必须是正整数");
                return;
              }
              Navigator.pop(ctx, true);
            },
            child: const Text("保存"),
          ),
        ],
      ),
    );
    if (result != true) return;
    try {
      final body = <String, dynamic>{"username": nameCtrl.text.trim()};
      if (clearHikarinagi) {
        body["clear_hikarinagi"] = true;
      } else if (hikarinagiIdCtrl.text.trim().isNotEmpty &&
          hikarinagiIdCtrl.text.trim() != originalHikarinagiId?.toString()) {
        body["hikarinagi_user_id"] = int.parse(hikarinagiIdCtrl.text.trim());
      }
      if (passCtrl.text.isNotEmpty) body["password"] = passCtrl.text;
      final originalId = u["oauth_user_id"];
      final nextmoeId = int.tryParse(nextmoeIdCtrl.text.trim());
      if (nextmoeId != null && nextmoeId > 0) {
        if (nextmoeId != originalId) body["nextmoe_user_id"] = nextmoeId;
      } else if (originalId != null) {
        body["clear_nextmoe"] = true;
      }
      final resp = await http.put(
        Uri.parse("${widget.api.baseUrl}/api/auth/users/${u["id"]}"),
        headers: await _authHeaders,
        body: jsonEncode(body),
      );
      if (resp.statusCode == 200) {
        _loadUsers();
        if (mounted) _toast(context, "更新成功");
      } else {
        final data = jsonDecode(resp.body);
        if (mounted) _toast(context, data["detail"] ?? "更新失败");
      }
    } catch (_) {
      if (mounted) _toast(context, "更新失败");
    }
  }

  Future<void> _deleteUser(int userId, String username) async {
    final confirmed = await confirmDestructiveAction(context, section: '设置　/　用户管理', title: '删除用户？', item: username, message: '此用户将无法再登录。此操作不可撤销。', action: '删除用户');
    if (confirmed != true) return;
    try {
      final resp = await http.delete(
        Uri.parse("${widget.api.baseUrl}/api/auth/users/$userId"),
        headers: await _authHeaders,
      );
      if (resp.statusCode == 200) {
        _loadUsers();
        if (mounted) _toast(context, "已删除");
      } else {
        final data = jsonDecode(resp.body);
        if (mounted) _toast(context, data["detail"] ?? "删除失败");
      }
    } catch (_) {
      if (mounted) _toast(context, "删除失败");
    }
  }

  Future<void> _createUser() async {
    final nameCtrl = TextEditingController();
    final passCtrl = TextEditingController();
    final nextmoeIdCtrl = TextEditingController();
    final hikarinagiIdCtrl = TextEditingController();
    final result = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("创建用户"),
        content: SingleChildScrollView(
            child: SizedBox(
                width: 420,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: nameCtrl,
                      decoration: const InputDecoration(
                          labelText: "用户名", isDense: true),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: passCtrl,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: "密码（可留空）",
                        helperText: "至少设置密码，或填写一种第三方账号 ID",
                        helperMaxLines: 3,
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: nextmoeIdCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: "NextMoe 用户 ID（可选）",
                        helperText: "填写后该用户首次 NextMoe 登录会自动完成绑定",
                        helperMaxLines: 3,
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: hikarinagiIdCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: "Hikarinagi 用户 ID（可选）",
                        helperText: "填写后该用户首次 Hikarinagi 登录会自动完成绑定",
                        helperMaxLines: 3,
                        isDense: true,
                      ),
                    ),
                  ],
                ))),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text("取消")),
          FilledButton(
            onPressed: () {
              if (nameCtrl.text.trim().isEmpty) return;
              final password = passCtrl.text;
              if (password.isNotEmpty && password.length < 4) return;
              final nextmoeId = nextmoeIdCtrl.text.trim();
              final hikarinagiId = hikarinagiIdCtrl.text.trim();
              if (password.isEmpty &&
                  nextmoeId.isEmpty &&
                  hikarinagiId.isEmpty) {
                _toast(context, "请设置密码或填写一种第三方账号 ID");
                return;
              }
              if ([nextmoeId, hikarinagiId].any((id) =>
                  id.isNotEmpty &&
                  (int.tryParse(id) == null || int.parse(id) <= 0))) {
                _toast(context, "第三方用户 ID 必须是正整数");
                return;
              }
              Navigator.pop(ctx, true);
            },
            child: const Text("创建"),
          ),
        ],
      ),
    );
    if (result != true) return;
    try {
      final body = <String, dynamic>{
        "username": nameCtrl.text.trim(),
        "role": "user",
      };
      if (passCtrl.text.isNotEmpty) body["password"] = passCtrl.text;
      final nextmoeId = int.tryParse(nextmoeIdCtrl.text.trim());
      final hikarinagiId = int.tryParse(hikarinagiIdCtrl.text.trim());
      if (hikarinagiId != null) body["hikarinagi_user_id"] = hikarinagiId;
      if (nextmoeId != null && nextmoeId > 0) {
        body["nextmoe_user_id"] = nextmoeId;
      }
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/auth/users"),
        headers: await _authHeaders,
        body: jsonEncode(body),
      );
      if (resp.statusCode == 200) {
        _loadUsers();
        if (mounted) _toast(context, "创建成功");
      } else {
        final data = jsonDecode(resp.body);
        if (mounted) _toast(context, data["detail"] ?? "创建失败");
      }
    } catch (_) {
      if (mounted) _toast(context, "创建失败");
    }
  }

  List<Widget> _oauthChips(Map<dynamic, dynamic> user) {
    final bindings = user["oauth_bindings"];
    if (bindings is List && bindings.isNotEmpty) {
      return [
        for (final binding in bindings)
          if (binding is Map)
            _providerChip(
              provider: binding["provider"]?.toString() ?? "nextmoe",
              name: binding["name"]?.toString() ?? "",
              userId: binding["user_id"]?.toString() ?? "",
              pending: binding["bound"] != true,
            ),
      ];
    }
    if (user["oauth_user_id"] != null) {
      return [
        _providerChip(
          provider: "nextmoe",
          name: "",
          userId: user["oauth_user_id"].toString(),
          pending: true,
        ),
      ];
    }
    return const [];
  }

  Widget _providerChip({
    required String provider,
    required String name,
    required String userId,
    bool pending = false,
  }) {
    final isHikarinagi = provider == "hikarinagi";
    final label = isHikarinagi ? "Hikarinagi" : "未萌";
    final color = isHikarinagi ? Colors.pink : Colors.indigo;
    final displayName = name.length > 12 ? "${name.substring(0, 12)}…" : name;
    final idLabel = userId.isEmpty ? "" : " (#$userId)";
    final text = pending
        ? "$label · 待绑定$idLabel"
        : "$label · ${displayName.isEmpty ? "已绑定" : displayName}$idLabel";
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: Image.asset(
              sourceIconAsset(provider) ?? nextmoeSourceIcon,
              width: 12,
              height: 12,
              fit: BoxFit.cover,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            text,
            style: TextStyle(
              fontSize: 11,
              color: color,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _plainChip(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _roleChip(String role) {
    Color color;
    String label;
    switch (role) {
      case "admin":
        color = Colors.blue;
        label = "管理员";
        break;
      default:
        color = Colors.grey;
        label = "普通用户";
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(label,
          style: TextStyle(
              fontSize: 11, color: color, fontWeight: FontWeight.w600)),
    );
  }

  Widget _statusChip(String status) {
    final active = status == "active";
    final color = active ? Colors.green : Colors.red;
    final label = active ? "正常" : "已停用";
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(label, style: TextStyle(fontSize: 11, color: color)),
    );
  }

  List<PopupMenuEntry<String>> _buildActions(Map<String, dynamic> u) {
    final role = u["role"]?.toString() ?? "user";
    final isSelf = u["id"] == _currentUserId;
    final actions = <PopupMenuEntry<String>>[];

    if (isSelf) {
      actions.add(const PopupMenuItem(
          enabled: false, value: "", child: Text("（当前登录账号）")));
      return actions;
    }

    actions.add(const PopupMenuItem(
        value: "edit",
        child: ListTile(
          leading: Icon(Icons.edit_outlined),
          title: Text("编辑"),
          dense: true,
          contentPadding: EdgeInsets.zero,
        )));

    if (role == "user") {
      actions.add(const PopupMenuItem(
          value: "set_admin",
          child: ListTile(
            leading:
                Icon(Icons.admin_panel_settings_outlined, color: Colors.blue),
            title: Text("设为管理员"),
            dense: true,
            contentPadding: EdgeInsets.zero,
          )));
    } else if (role == "admin") {
      actions.add(const PopupMenuItem(
          value: "remove_admin",
          child: ListTile(
            leading: Icon(Icons.person_remove_outlined, color: Colors.orange),
            title: Text("取消管理员"),
            dense: true,
            contentPadding: EdgeInsets.zero,
          )));
    }

    if (actions.isNotEmpty) actions.add(const PopupMenuDivider());
    actions.add(const PopupMenuItem(
        value: "delete",
        child: ListTile(
          leading: Icon(Icons.delete_outline, color: Colors.red),
          title: Text("删除", style: TextStyle(color: Colors.red)),
          dense: true,
          contentPadding: EdgeInsets.zero,
        )));

    return actions;
  }

  Future<void> _handleAction(String action, Map<String, dynamic> u) async {
    switch (action) {
      case "edit":
        await _editUser(u);
        break;
      case "set_admin":
        await _setRole(u, "admin");
        break;
      case "remove_admin":
        await _setRole(u, "user");
        break;
      case "delete":
        await _deleteUser(u["id"], u["username"] ?? "");
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      title: "用户管理",
      subtitle: "管理服务器用户、角色和账号状态",
      leading: const Icon(Icons.manage_accounts_outlined, size: 24),
      scrollable: false,
      padding: EdgeInsets.zero,
      floatingActionButton: FloatingActionButton.small(
        onPressed: _loading ? null : _createUser,
        tooltip: "创建用户",
        child: const Icon(Icons.person_add_outlined),
      ),
      child: _loading && _users.isEmpty
          ? const PagePending(label: '正在读取用户')
          : _users.isEmpty
              ? (_usersError != null
                  ? AppStateView(
                      icon: Icons.error_outline_rounded,
                      title: "无法读取用户",
                      message: _usersError,
                      action: FilledButton(
                        onPressed: _loadUsers,
                        child: const Text("重试"),
                      ),
                    )
                  : const AppStateView(
                      icon: Icons.people_outline,
                      title: "暂无用户",
                      message: "当前服务器还没有可管理的用户",
                    ))
              : ListView.separated(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  itemCount: _users.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (ctx, i) {
                    final u = _users[i];
                    final role = u["role"]?.toString() ?? "user";
                    final status = u["status"]?.toString() ?? "active";
                    final isSelf = u["id"] == _currentUserId;
                    final actions = _buildActions(u);
                    return Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: cardBg(context),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: cardBorder(context)),
                      ),
                      child: Row(
                        children: [
                          CircleAvatar(
                            radius: 18,
                            backgroundColor:
                                Theme.of(context).colorScheme.primaryContainer,
                            child: Text(
                              (u["username"] ?? "?")[0].toUpperCase(),
                              style: TextStyle(
                                  fontSize: 14,
                                  color: Theme.of(context).colorScheme.primary),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Text(u["username"] ?? "",
                                        style: const TextStyle(
                                            fontWeight: FontWeight.w500,
                                            fontSize: 15)),
                                    if (isSelf) ...[
                                      const SizedBox(width: 6),
                                      Text("(我)",
                                          style: TextStyle(
                                              fontSize: 12,
                                              color: Theme.of(context)
                                                  .colorScheme
                                                  .primary)),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Wrap(spacing: 6, runSpacing: 6, children: [
                                  _roleChip(role),
                                  _statusChip(status),
                                  ..._oauthChips(u),
                                  if (u["password_set"] == false)
                                    _plainChip("无本地密码", Colors.orange),
                                ]),
                              ],
                            ),
                          ),
                          if (actions.isNotEmpty &&
                              !(actions.length == 1 &&
                                  actions.first is PopupMenuItem &&
                                  (actions.first as PopupMenuItem).enabled ==
                                      false))
                            PopupMenuButton<String>(
                              enabled: !_loading,
                              onSelected: (action) => _handleAction(action, u),
                              itemBuilder: (_) => actions,
                              icon: const Icon(Icons.more_vert, size: 20),
                            ),
                        ],
                      ),
                    );
                  },
                ),
    );
  }
}
