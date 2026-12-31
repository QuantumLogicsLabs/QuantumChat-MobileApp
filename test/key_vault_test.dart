import 'package:flutter_test/flutter_test.dart';
import 'package:quantumchat/crypto/key_vault.dart';
import 'package:quantumchat/models/models.dart';

/// Made by the website's own `frontend/src/crypto/keyVault.js` from throwaway keys.
const _websitePassphrase = 'correct horse battery – ünïcode';
final _websiteKeys = [for (var i = 1; i <= 5; i++) '$i' * 64];
const _websiteRecord = {
  'ciphertext':
      'nr7Wn2hHCRTyo2Jek9ga066yQjVisK542YB8mQ1RmQCyalAdV0rH5Z1CyF0pw6iigZkUGqsx8dAf+2ePCbBZ3QuSY0oUp5pb8UgBCPp23J3bcogAOwLbC9hvrzBkWnRJMtEAkvubqOhhXv92UMvRHwB1mkHaRVkg39E0tHUkUJUGZmMHZ1Ck/9pUdkgqCd0ycKbWLI0+3khl8DbHzTrTVxieSnArnVGqs3TvPdsNkypr/SjDSyZvBar6kYrlPw4YGNtTiHhyMcOJbI6+0Lc2Wu30GliY9LwDsQlKNqZ3WxNffZM4TcrpFmIvjEJ1idmFzax7iSTTR43HjnAHD6W/qzAbQyAcgQW5p/KhDmDwRyM2LognRaHufXGCQ17yc3VHZ8Rpdrnwvk1RVak7imqI91FQL1PJ649JrH0hLVOHE2ol+h8R45+tfaHdnClrX2FwYrSFwQxNQLppV/oD4iEqWw==',
  'nonce': 'Y8nXfaJTHUq6j+ZT',
  'salt': 'gQqCdOansaLK7JkSeZF4fQ==',
  'kdf': 'pbkdf2',
  'updatedAt': '2026-12-01T10:00:00.000Z',
};

void main() {
  test('opens a backup made on the website', () async {
    final record = KeyVaultRecord.fromJson(_websiteRecord);
    expect(await openKeyVault(_websitePassphrase, record), _websiteKeys);
    expect(record.updatedAt, DateTime.utc(2026, 12, 1, 10));
  });

  test('a wrong passphrase or damaged backup is refused with a readable message', () async {
    final record = KeyVaultRecord.fromJson(_websiteRecord);
    final damaged = KeyVaultRecord(ciphertext: 'AAAA', nonce: record.nonce, salt: record.salt);
    final refused = throwsA(isA<ApiException>().having((e) => e.message, 'message', contains('Wrong passphrase')));
    await Future.wait([
      expectLater(openKeyVault('wrong', record), refused),
      expectLater(openKeyVault(_websitePassphrase, damaged), refused),
    ]);
  });

  test('a backup made in the app opens again, and never contains the keys in the clear', () async {
    final record = await sealKeyVault('my passphrase', _websiteKeys);
    expect(record.toJson().toString(), isNot(contains(_websiteKeys.first)));
    expect(await openKeyVault('my passphrase', KeyVaultRecord.fromJson(record.toJson())), _websiteKeys);
  });
}
