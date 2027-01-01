import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'logger_service.dart';

class SecureStore {
  // Ad-hoc Mac builds use the login keychain without a provisioned access group.
  static const _storage = FlutterSecureStorage(
    mOptions: MacOsOptions(accountName: 'com.github.senarepo', useDataProtectionKeyChain: false),
  );
  static final _volatile = <String, String?>{};
  static final unavailable = ValueNotifier(false);
  static Future<void> _pending = Future.value();

  static Future<T> _serial<T>(Future<T> Function() action) {
    final result = _pending.then((_) => action());
    _pending = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  static String _marker(String key) =>
      'secure_store_invalid_${sha256.convert(utf8.encode(key))}';

  static void _warn() {
    if (!unavailable.value) LoggerService().warn('系统安全存储不可用，凭据仅在本次运行有效');
    unavailable.value = true;
  }

  static Future<void> _write(
    SharedPreferences prefs,
    String key,
    String? value,
  ) async {
    final marker = _marker(key);
    // A failed overwrite or logout must not resurrect an older keychain value on restart.
    if (!await prefs.setBool(marker, true)) throw StateError('无法更新凭据状态');
    _volatile[key] = value;
    if (prefs.containsKey(key) && !await prefs.remove(key)) {
      throw StateError('无法清除旧凭据');
    }
    try {
      if (value == null) {
        await _storage.delete(key: key);
      } else {
        await _storage.write(key: key, value: value);
      }
      if (await prefs.remove(marker)) _volatile.remove(key);
    } catch (_) {
      _warn();
    }
  }

  static Future<String?> getString(String key) => _serial(() async {
    if (_volatile.containsKey(key)) return _volatile[key];
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_marker(key)) == true) {
      if (prefs.containsKey(key)) await prefs.remove(key);
      return null;
    }
    String? secure;
    try {
      secure = await _storage.read(key: key);
    } catch (_) {
      _warn();
    }
    final legacy = prefs.getString(key);
    if (legacy == null) return secure;
    if (secure != null && secure.isNotEmpty) {
      await prefs.remove(key);
      return secure;
    }
    await _write(prefs, key, legacy);
    return legacy;
  });

  static Future<void> migrateLegacy() async {
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys()) {
      if (const {'auth_token', 'auth_session', 'user_profiles'}.contains(key) ||
          RegExp(
            r'^(?:nextmoe|hikarinagi)_(?:access_token|refresh_token|expires_at)::',
          ).hasMatch(key)) {
        await getString(key);
      }
    }
  }

  static Future<void> setString(String key, String value) => _serial(
    () async => _write(await SharedPreferences.getInstance(), key, value),
  );

  static Future<void> delete(String key) => _serial(
    () async => _write(await SharedPreferences.getInstance(), key, null),
  );
}
