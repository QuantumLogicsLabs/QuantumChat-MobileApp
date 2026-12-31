import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import '../models/models.dart';

/// Passphrase-protected key backup, byte-compatible with the website's
/// `frontend/src/crypto/keyVault.js`: PBKDF2-SHA256 derives an AES-256-GCM key,
/// and the 16-byte tag follows the ciphertext. The server only stores the result.
const _iterations = 310000;
const _tagBytes = 16;
const minVaultPassphraseLength = 8;

class KeyVaultRecord {
  const KeyVaultRecord({
    required this.ciphertext,
    required this.nonce,
    required this.salt,
    this.kdf = 'pbkdf2',
    this.updatedAt,
  });

  final String ciphertext;
  final String nonce;
  final String salt;
  final String kdf;
  final DateTime? updatedAt;

  factory KeyVaultRecord.fromJson(Map<String, dynamic> json) => KeyVaultRecord(
        ciphertext: json['ciphertext'] as String? ?? '',
        nonce: json['nonce'] as String? ?? '',
        salt: json['salt'] as String? ?? '',
        kdf: json['kdf'] as String? ?? 'pbkdf2',
        updatedAt: DateTime.tryParse('${json['updatedAt'] ?? ''}'),
      );

  Map<String, dynamic> toJson() => {'ciphertext': ciphertext, 'nonce': nonce, 'salt': salt, 'kdf': kdf};
}

Future<SecretKey> _deriveKey(String passphrase, List<int> salt) {
  return Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: _iterations, bits: 256)
      .deriveKey(secretKey: SecretKey(utf8.encode(passphrase)), nonce: salt);
}

List<int> _randomBytes(int length) {
  final random = Random.secure();
  return List<int>.generate(length, (_) => random.nextInt(256));
}

/// Encrypts the account's secret keys. Takes a few seconds, off the UI thread.
Future<KeyVaultRecord> sealKeyVault(String passphrase, List<String> secretKeys) {
  final salt = _randomBytes(16);
  final nonce = _randomBytes(12);
  return Isolate.run(() async {
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(jsonEncode(secretKeys)),
      secretKey: await _deriveKey(passphrase, salt),
      nonce: nonce,
    );
    return KeyVaultRecord(
      ciphertext: base64Encode([...box.cipherText, ...box.mac.bytes]),
      nonce: base64Encode(nonce),
      salt: base64Encode(salt),
    );
  });
}

/// Decrypts a backup made by this app or the website.
Future<List<String>> openKeyVault(String passphrase, KeyVaultRecord record) async {
  if (record.kdf != 'pbkdf2') {
    throw ApiException('This backup was made by a newer version of QuantumChat. Update the app to open it.');
  }
  final keys = await Isolate.run<List<String>?>(() async {
    try {
      final sealed = base64Decode(record.ciphertext);
      final clear = await AesGcm.with256bits().decrypt(
        SecretBox(
          sealed.sublist(0, sealed.length - _tagBytes),
          nonce: base64Decode(record.nonce),
          mac: Mac(sealed.sublist(sealed.length - _tagBytes)),
        ),
        secretKey: await _deriveKey(passphrase, base64Decode(record.salt)),
      );
      return (jsonDecode(utf8.decode(clear)) as List<dynamic>).cast<String>();
    } catch (_) {
      return null;
    }
  });
  if (keys == null) throw ApiException('Wrong passphrase, or the backup is damaged.');
  return keys;
}
