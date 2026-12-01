import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sena_repo/services/secure_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'failed keychain migration and logout never store credential strings in preferences',
    () async {
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => throw PlatformException(code: 'unavailable'),
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      SharedPreferences.setMockInitialValues({'auth_token': 'old-fixture'});
      await SecureStore.migrateLegacy();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('auth_token'), isNull);
      expect(await SecureStore.getString('auth_token'), 'old-fixture');
      await SecureStore.setString('auth_token', 'new-fixture');
      expect(await SecureStore.getString('auth_token'), 'new-fixture');
      expect(prefs.getKeys().map(prefs.get).whereType<String>(), isEmpty);
      expect(SecureStore.unavailable.value, isTrue);
      await SecureStore.delete('auth_token');
      expect(await SecureStore.getString('auth_token'), isNull);
      expect(prefs.getKeys().map(prefs.get), contains(true));
    },
  );
}
