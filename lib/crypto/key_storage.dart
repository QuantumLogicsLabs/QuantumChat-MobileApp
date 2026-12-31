import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config.dart';
import 'qc_crypto.dart';

const _tokenKey = 'qc_token';
const _userKey = 'qc_user';
const _sessionIdKey = 'qc_session_id';
const _apiBaseKey = 'qc_api_base';
const _aiApiBaseKey = 'qc_ai_api_base';
const _themeKey = 'qc_theme';
const _appIconKey = 'qc_app_icon';
const _rememberEmailKey = 'qc_remember_email';
const _keyringPrefix = 'qc_keyring_';
const _readPrefix = 'qc_read_';
const _activityPrefix = 'qc_activity_';
const _wallpaperKey = 'qc_wallpaper';
const _languageKey = 'qc_language';
const _archivePrefix = 'qc_archived_chats_';
const _hiddenPrefix = 'qc_hidden_chats_';
const _starredPrefix = 'qc_starred_';
const _deletedPrefix = 'qc_deleted_for_me_';
const _disappearPrefix = 'qc_disappear_';

class KeyringEntry {
  const KeyringEntry({
    required this.publicKey,
    required this.secretKey,
    required this.createdAt,
  });

  final String publicKey;
  final String secretKey;
  final int createdAt;

  Map<String, dynamic> toJson() => {
        'publicKey': publicKey,
        'secretKey': secretKey,
        'createdAt': createdAt,
      };

  factory KeyringEntry.fromJson(Map<String, dynamic> json) => KeyringEntry(
        publicKey: (json['publicKey'] as String).toLowerCase(),
        secretKey: json['secretKey'] as String,
        createdAt: json['createdAt'] as int? ?? 0,
      );
}

/// The phone's secure storage failed or never answered, so nothing is known
/// about which keys it holds. Never treat this as "no keys".
class KeyringUnavailableException implements Exception {
  const KeyringUnavailableException([this.cause]);
  final Object? cause;

  @override
  String toString() => "This phone's secure storage didn't respond. Your encryption keys were not changed.";
}

enum KeyringStatus {
  /// Not checked yet.
  unknown,

  /// This phone holds every key the account currently publishes.
  ready,

  /// This phone holds keys for the account, but not all of the current ones.
  outdated,

  /// This phone holds no keys for the account.
  missing,

  /// Secure storage could not be read.
  unavailable,
}

class ConversationActivity {
  const ConversationActivity({required this.at, this.from});
  final String at;
  final String? from;
}

class KeyStorage {
  KeyStorage._();
  static final KeyStorage instance = KeyStorage._();

  @visibleForTesting
  KeyStorage.forTesting();

  // resetOnError must stay off: it makes the plugin delete every account's
  // private keys as soon as one read or write fails, and nobody can recover them.
  @visibleForTesting
  static const androidOptions = AndroidOptions(encryptedSharedPreferences: true);
  final FlutterSecureStorage _secure = const FlutterSecureStorage(aOptions: androidOptions);

  /// The first access after launch can take several seconds on slow phones.
  static const _secureTimeout = Duration(seconds: 15);

  final Map<String, List<KeyringEntry>> _rings = {};
  final Map<String, Future<List<KeyringEntry>>> _pendingReads = {};
  Future<void> _lastWrite = Future.value();

  SharedPreferences? _prefs;

  Future<void> init() async {
    _prefs ??= await SharedPreferences.getInstance();
  }

  SharedPreferences get prefs {
    final p = _prefs;
    if (p == null) {
      throw StateError('KeyStorage.init() must run before use');
    }
    return p;
  }

  Future<T> _guard<T>(Future<T> Function() access) async {
    try {
      return await access().timeout(_secureTimeout);
    } catch (e) {
      throw KeyringUnavailableException(e);
    }
  }

  /// Every key pair this phone has held for the account, oldest first.
  /// Throws [KeyringUnavailableException] when storage can't be read.
  Future<List<KeyringEntry>> getKeyring(String userId) async {
    final cached = _rings[userId];
    if (cached != null) return cached;
    final pending = _pendingReads[userId] ??= _guard(() async {
      final raw = await _secure.read(key: _keyringPrefix + userId);
      if (raw == null || raw.isEmpty) return const <KeyringEntry>[];
      final list = jsonDecode(raw) as List<dynamic>;
      return List<KeyringEntry>.unmodifiable(
        list.map((e) => KeyringEntry.fromJson(e as Map<String, dynamic>)),
      );
    });
    try {
      return _rings[userId] = await pending;
    } finally {
      unawaited(_pendingReads.remove(userId));
    }
  }

  /// Adds a key set as the account's newest one and keeps all earlier keys,
  /// which are still needed to read older messages.
  Future<void> addKeySetToRing(String userId, List<KeyPairHex> keyPairs) {
    return _lastWrite = _lastWrite.catchError((_) {}).then((_) async {
      // Throws if the existing keys can't be read, so they are never overwritten.
      final ring = await getKeyring(userId);
      final createdAt = DateTime.now().millisecondsSinceEpoch;
      final added = [
        for (final k in keyPairs)
          KeyringEntry(publicKey: k.publicKey.toLowerCase(), secretKey: k.secretKey, createdAt: createdAt),
      ];
      final addedKeys = added.map((k) => k.publicKey).toSet();
      final next = List<KeyringEntry>.unmodifiable([
        ...ring.where((k) => !addedKeys.contains(k.publicKey)),
        ...added,
      ]);
      final value = jsonEncode(next.map((e) => e.toJson()).toList());
      await _guard(() => _secure.write(key: _keyringPrefix + userId, value: value));
      final saved = await _guard(() => _secure.read(key: _keyringPrefix + userId));
      if (saved != value) throw const KeyringUnavailableException('saved keys did not read back');
      _rings[userId] = next;
    });
  }

  /// Proves keys can be saved before an account is created that depends on them.
  Future<void> ensureKeysCanBeSaved() async {
    const key = 'qc_storage_check';
    final value = '${DateTime.now().microsecondsSinceEpoch}';
    await _guard(() => _secure.write(key: key, value: value));
    final saved = await _guard(() => _secure.read(key: key));
    if (saved != value) throw const KeyringUnavailableException('storage check did not read back');
    await _guard(() => _secure.delete(key: key));
  }

  /// The keys to use for the account now: the ones it publishes, or the newest
  /// set on this phone when none of those are here.
  Future<List<KeyringEntry>> getCurrentKeySet(String userId, {List<String> publishedKeys = const []}) async {
    final ring = await getKeyring(userId);
    final published = publishedKeys.map((k) => k.toLowerCase()).toSet();
    final current = ring.where((k) => published.contains(k.publicKey)).toList();
    if (current.isNotEmpty) return current;
    return ring.length <= keySetSize ? ring : ring.sublist(ring.length - keySetSize);
  }

  Future<String?> findSecretKeyForPublicKey(String userId, String? publicKeyHex) async {
    if (publicKeyHex == null || publicKeyHex.isEmpty) return null;
    final target = publicKeyHex.toLowerCase();
    for (final k in await getKeyring(userId)) {
      if (k.publicKey == target) return k.secretKey;
    }
    return null;
  }

  Future<KeyringStatus> keyringStatus(String userId, List<String> publishedKeys) async {
    final List<KeyringEntry> ring;
    try {
      ring = await getKeyring(userId);
    } on KeyringUnavailableException catch (e) {
      debugPrint('keyring: secure storage unavailable (${e.cause})');
      return KeyringStatus.unavailable;
    }
    final local = ring.map((k) => k.publicKey).toSet();
    final published = publishedKeys.map((k) => k.toLowerCase()).where((k) => k.isNotEmpty).toSet();
    final matched = published.where(local.contains).length;
    debugPrint('keyring: ${ring.length} keys on this phone, $matched of ${published.length} current keys found');
    if (ring.isEmpty) return KeyringStatus.missing;
    if (matched == published.length) return KeyringStatus.ready;
    return KeyringStatus.outdated;
  }

  /// Drops decrypted keys from memory on logout. The saved copies stay.
  void forgetCachedKeys() {
    _rings.clear();
    _pendingReads.clear();
  }

  /// Deletes the saved keys of every account on this phone. Only for storage
  /// that can no longer be read, and only after the user confirmed it.
  Future<void> eraseAllKeys() async {
    await _guard(_secure.deleteAll);
    forgetCachedKeys();
  }

  Future<void> saveSession(String token, Map<String, dynamic> user, [String? sessionId]) async {
    await prefs.setString(_tokenKey, token);
    await prefs.setString(_userKey, jsonEncode(user));
    if (sessionId != null) {
      await prefs.setString(_sessionIdKey, sessionId);
    }
  }

  String? getToken() => prefs.getString(_tokenKey);

  String? getSessionId() => prefs.getString(_sessionIdKey);

  Map<String, dynamic>? getStoredUser() {
    final raw = prefs.getString(_userKey);
    if (raw == null) return null;
    try {
      final user = jsonDecode(raw) as Map<String, dynamic>;
      if (user['id'] == null) {
        clearSession();
        return null;
      }
      return user;
    } catch (_) {
      clearSession();
      return null;
    }
  }

  void clearSession() {
    prefs.remove(_tokenKey);
    prefs.remove(_userKey);
    prefs.remove(_sessionIdKey);
  }

  String? getApiBase() {
    final saved = prefs.getString(_apiBaseKey);
    if (saved != null && AppConfig.disabledApiBases.contains(saved)) return null;
    return saved;
  }
  Future<void> setApiBase(String url) => prefs.setString(_apiBaseKey, url.replaceAll(RegExp(r'/$'), ''));

  String? getAiApiBase() => prefs.getString(_aiApiBaseKey);
  Future<void> setAiApiBase(String url) => prefs.setString(_aiApiBaseKey, url.replaceAll(RegExp(r'/$'), ''));
  Future<void> clearAiApiBase() => prefs.remove(_aiApiBaseKey);

  String? getThemeId() => prefs.getString(_themeKey);
  Future<void> setThemeId(String id) => prefs.setString(_themeKey, id);

  String? getAppIconId() => prefs.getString(_appIconKey);
  Future<void> setAppIconId(String id) => prefs.setString(_appIconKey, id);

  String? getWallpaper() => prefs.getString(_wallpaperKey);
  Future<void> setWallpaper(String value) => prefs.setString(_wallpaperKey, value);
  Future<void> clearWallpaper() => prefs.remove(_wallpaperKey);

  String? getLanguage() => prefs.getString(_languageKey);
  Future<void> setLanguage(String code) => prefs.setString(_languageKey, code);

  String? getRememberedEmail() => prefs.getString(_rememberEmailKey);
  Future<void> setRememberedEmail(String? email) async {
    if (email == null || email.isEmpty) {
      await prefs.remove(_rememberEmailKey);
    } else {
      await prefs.setString(_rememberEmailKey, email);
    }
  }

  String conversationKeyForUser(String peerId) => 'dm:$peerId';
  String conversationKeyForGroup(String groupId) => 'group:$groupId';

  String? getLastReadAt(String userId, String conversationKey) {
    return prefs.getString('$_readPrefix${userId}_$conversationKey');
  }

  /// Marks everything known so far as read. Uses the newest message's own time,
  /// because this phone's clock may differ from the server's.
  Future<void> markConversationRead(String userId, String conversationKey) {
    return prefs.setString(
      '$_readPrefix${userId}_$conversationKey',
      getConversationActivity(userId, conversationKey)?.at ?? DateTime.now().toUtc().toIso8601String(),
    );
  }

  Future<void> setConversationActivity(
    String userId,
    String conversationKey, {
    required String at,
    String? from,
  }) {
    return prefs.setString(
      '$_activityPrefix${userId}_$conversationKey',
      jsonEncode({'at': at, 'from': from}),
    );
  }

  ConversationActivity? getConversationActivity(String userId, String conversationKey) {
    final raw = prefs.getString('$_activityPrefix${userId}_$conversationKey');
    if (raw == null) return null;
    try {
      final parsed = jsonDecode(raw) as Map<String, dynamic>;
      final at = parsed['at'] as String?;
      if (at == null) return null;
      return ConversationActivity(at: at, from: parsed['from'] as String?);
    } catch (_) {
      return null;
    }
  }

  /// Peer user ids that have local DM activity (`dm:<peerId>` keys).
  List<String> listActiveDmPeerIds(String userId) {
    final prefix = '$_activityPrefix${userId}_dm:';
    final out = <String>[];
    for (final key in prefs.getKeys()) {
      if (!key.startsWith(prefix)) continue;
      final peerId = key.substring(prefix.length);
      if (peerId.isNotEmpty) out.add(peerId);
    }
    return out;
  }

  bool isUnread(String userId, String conversationKey, String? activityAt, String? activityFrom) {
    if (activityAt == null) return false;
    if (activityFrom != null && activityFrom == userId) return false;
    final lastRead = getLastReadAt(userId, conversationKey);
    if (lastRead == null) return true;
    return activityAt.compareTo(lastRead) > 0;
  }

  List<String> _readStringList(String prefix, String userId) {
    final raw = prefs.getString('$prefix$userId');
    if (raw == null) return [];
    try {
      final parsed = jsonDecode(raw) as List<dynamic>;
      return parsed.map((e) => '$e').toList();
    } catch (_) {
      return [];
    }
  }

  Future<List<String>> _writeStringList(String prefix, String userId, List<String> list) async {
    await prefs.setString('$prefix$userId', jsonEncode(list));
    return list;
  }

  List<String> getArchivedChatKeys(String userId) => _readStringList(_archivePrefix, userId);

  bool isChatArchived(String userId, String conversationKey) {
    return getArchivedChatKeys(userId).contains(conversationKey);
  }

  Future<List<String>> toggleArchiveChat(String userId, String conversationKey) async {
    final current = getArchivedChatKeys(userId);
    if (current.contains(conversationKey)) {
      return _writeStringList(_archivePrefix, userId, current.where((k) => k != conversationKey).toList());
    }
    return _writeStringList(_archivePrefix, userId, [...current, conversationKey]);
  }

  List<String> getHiddenChatIds(String userId) => _readStringList(_hiddenPrefix, userId);

  Future<List<String>> hideChat(String userId, String peerId) async {
    final next = {...getHiddenChatIds(userId), peerId};
    return _writeStringList(_hiddenPrefix, userId, next.toList());
  }

  Future<List<String>> unhideChat(String userId, String peerId) async {
    return _writeStringList(
      _hiddenPrefix,
      userId,
      getHiddenChatIds(userId).where((id) => id != peerId).toList(),
    );
  }

  /// Starred messages, newest star first, exactly as the server sent them: what
  /// is saved here stays encrypted.
  List<Map<String, dynamic>> getStarred(String userId) {
    try {
      final saved = jsonDecode(prefs.getString('$_starredPrefix$userId') ?? '[]') as List<dynamic>;
      return saved.whereType<Map<String, dynamic>>().toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> setStarred(String userId, List<Map<String, dynamic>> messages) =>
      prefs.setString('$_starredPrefix$userId', jsonEncode(messages));

  /// Messages the user removed on this phone only.
  Set<String> getDeletedForMe(String userId) => _readStringList(_deletedPrefix, userId).toSet();

  Future<void> deleteForMe(String userId, String messageId) =>
      _writeStringList(_deletedPrefix, userId, {...getDeletedForMe(userId), messageId}.toList());

  /// How long new messages in a chat last, in seconds. 0 keeps them.
  int getDisappearSeconds(String userId, String conversationKey) =>
      prefs.getInt('$_disappearPrefix${userId}_$conversationKey') ?? 0;

  Future<void> setDisappearSeconds(String userId, String conversationKey, int seconds) =>
      prefs.setInt('$_disappearPrefix${userId}_$conversationKey', seconds);
}
