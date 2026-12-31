import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quantumchat/crypto/key_storage.dart';
import 'package:quantumchat/crypto/qc_crypto.dart';

import 'support/fake_secure_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeSecureStorage phone;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    phone = FakeSecureStorage();
  });
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  List<String> publicKeys(List<KeyPairHex> set) => set.map((k) => k.publicKey).toList();

  test('a failed read never overwrites the keys already on the phone', () async {
    final first = generateKeySet();
    await KeyStorage.forTesting().addKeySetToRing('me', first);
    final before = Map.of(phone.values);

    phone.failReads = true;
    final storage = KeyStorage.forTesting();
    await expectLater(storage.getKeyring('me'), throwsA(isA<KeyringUnavailableException>()));
    await expectLater(storage.addKeySetToRing('me', generateKeySet()), throwsA(isA<KeyringUnavailableException>()));
    expect(phone.values, before);
    expect(await storage.keyringStatus('me', publicKeys(first)), KeyringStatus.unavailable);

    phone.failReads = false;
    expect(await storage.keyringStatus('me', publicKeys(first)), KeyringStatus.ready);
  });

  test('the plugin is told not to erase all keys when an access fails', () async {
    await KeyStorage.forTesting().getKeyring('me');
    final options = phone.calls.single.arguments['options'] as Map;
    expect(options['encryptedSharedPreferences'], 'true');
    expect(options['resetOnError'], 'false');
  });

  test('adding new keys keeps the old ones, and re-adding a set does not duplicate it', () async {
    final storage = KeyStorage.forTesting();
    final old = generateKeySet();
    final current = generateKeySet();
    await Future.wait([storage.addKeySetToRing('me', old), storage.addKeySetToRing('me', current)]);
    await storage.addKeySetToRing('me', old);
    final saved = jsonDecode(phone.values['qc_keyring_me']!) as List;
    expect(saved, hasLength(10));
    for (final k in [...old, ...current]) {
      expect(await storage.findSecretKeyForPublicKey('me', k.publicKey.toUpperCase()), k.secretKey);
    }
  });

  test('uses the keys the account publishes, not just the newest ones on the phone', () async {
    final storage = KeyStorage.forTesting();
    final published = generateKeySet();
    final neverPublished = generateKeySet();
    await storage.addKeySetToRing('me', published);
    await storage.addKeySetToRing('me', neverPublished);
    final used = await storage.getCurrentKeySet('me', publishedKeys: publicKeys(published));
    expect(used.map((k) => k.publicKey), publicKeys(published));
    final newest = await storage.getCurrentKeySet('me');
    expect(newest.map((k) => k.publicKey), publicKeys(neverPublished));
  });

  test('tells missing, outdated and current keys apart', () async {
    final storage = KeyStorage.forTesting();
    final old = generateKeySet();
    final current = generateKeySet();
    expect(await storage.keyringStatus('me', publicKeys(current)), KeyringStatus.missing);
    await storage.addKeySetToRing('me', old);
    expect(await storage.keyringStatus('me', publicKeys(current)), KeyringStatus.outdated);
    await storage.addKeySetToRing('me', current);
    expect(await storage.keyringStatus('me', publicKeys(current)), KeyringStatus.ready);
    expect(await storage.keyringStatus('someone else', publicKeys(current)), KeyringStatus.missing);
  });

  test('a sign-up is stopped early when the phone cannot save keys', () async {
    phone.failWrites = true;
    await expectLater(KeyStorage.forTesting().ensureKeysCanBeSaved(), throwsA(isA<KeyringUnavailableException>()));
    phone.failWrites = false;
    await KeyStorage.forTesting().ensureKeysCanBeSaved();
    expect(phone.values, isEmpty);
  });
}
