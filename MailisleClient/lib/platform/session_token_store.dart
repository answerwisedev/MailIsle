import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class SessionTokenStore {
  const SessionTokenStore();

  static const _harmony = MethodChannel('hm.answer.mailisle/session_tokens');
  static const _secure = FlutterSecureStorage(
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );

  bool get _usesHarmonyAssetStore =>
      !kIsWeb && defaultTargetPlatform.name == 'ohos';

  Future<String?> read(String key) => _usesHarmonyAssetStore
      ? _harmony.invokeMethod<String>('read', {'key': key})
      : _secure.read(key: key);

  Future<void> write(String key, String? token) {
    if (_usesHarmonyAssetStore) {
      return _harmony.invokeMethod<void>('write', {'key': key, 'token': token});
    }
    return token == null
        ? _secure.delete(key: key)
        : _secure.write(key: key, value: token);
  }
}
