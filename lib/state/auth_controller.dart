import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/api_client.dart';
import '../api/qc_socket.dart';
import '../config.dart';
import '../crypto/key_storage.dart';
import '../crypto/key_vault.dart';
import '../crypto/qc_crypto.dart';
import '../models/models.dart';
import '../widgets/avatar_cache.dart';

class AuthController extends ChangeNotifier {
  AuthController({required this.storage, required this.socket});

  final KeyStorage storage;
  final QcSocket socket;

  late ApiClient api;
  QcUser? user;
  String? error;

  /// Why the user was signed out, shown on the landing page.
  String? notice;

  /// Set when the app could not read its own settings at launch.
  String? startupError;
  bool loading = false;
  bool ready = false;

  /// What this phone knows about the signed-in account's private keys.
  KeyringStatus keyring = KeyringStatus.unknown;
  List<KeyPairHex>? _newKeySet;
  String? pending2faTempToken;
  bool pending2faRememberMe = true;

  String get apiBase => storage.getApiBase() ?? AppConfig.defaultApiBase;

  Future<void> bootstrap() async {
    startupError = null;
    try {
      await storage.init();
    } catch (e, st) {
      debugPrint('bootstrap: settings unavailable: $e\n$st');
      startupError = "QuantumChat couldn't read its settings on this phone.";
      notifyListeners();
      return;
    }
    api = ApiClient(
      baseUrl: AppConfig.apiUrl(apiBase),
      storage: storage,
      onSessionExpired: () => logout(notice: 'Your session has ended. Please sign in again.'),
    );
    final stored = storage.getStoredUser();
    final token = storage.getToken();

    // Always unlock the root gate first — never leave a black/native splash
    // waiting on secure-storage or network.
    if (stored != null && token != null) {
      try {
        user = QcUser.fromJson(stored);
      } catch (e, st) {
        debugPrint('bootstrap: cached user corrupt, clearing session: $e\n$st');
        storage.clearSession();
      }
    }
    ready = true;
    notifyListeners();
    if (user == null) return;

    await refreshKeyring();
    try {
      await refreshUser();
    } on ApiException catch (e) {
      // Offline or the server is busy: carry on with the saved session.
      debugPrint('bootstrap: account not refreshed: ${e.message}');
    }
    final current = storage.getToken();
    if (user != null && current != null) _connectSocket(current);
  }

  /// Points the app at another QuantumChat server.
  Future<void> setApiBase(String url) async {
    final base = url.trim().replaceAll(RegExp(r'(/api)?/*$'), '');
    final uri = Uri.tryParse(base);
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https')) || uri.host.isEmpty) {
      throw ApiException('Enter a full address that starts with https://');
    }
    await storage.setApiBase(base);
    api.baseUrl = AppConfig.apiUrl(base);
    notifyListeners();
    final token = storage.getToken();
    if (user == null || token == null) return;
    _connectSocket(token);
    await refreshUser();
  }

  /// Works out whether this phone can read the signed-in account's messages.
  Future<void> refreshKeyring() async {
    final u = user;
    if (u == null) return;
    final status = await storage.keyringStatus(u.id, u.publicKeys);
    if (user?.id != u.id) return;
    keyring = status;
    notifyListeners();
  }

  /// Re-reads the account from the server, for example after its email address
  /// was verified in a browser.
  Future<void> refreshUser() async {
    final id = user?.id;
    final token = storage.getToken();
    if (id == null || token == null) return;
    final data = await api.me();
    if (user?.id != id) return;
    final fresh = QcUser.fromJson(data['user'] as Map<String, dynamic>? ?? data);
    await storage.saveSession(data['token'] as String? ?? token, fresh.toJson());
    user = fresh;
    await refreshKeyring();
    notifyListeners();
  }

  void _connectSocket(String token) {
    final url = AppConfig.signalUrl(apiBase);
    if (url.isEmpty) {
      socket.disconnect();
      return;
    }
    socket.connect(url: url, token: token);
  }

  Future<bool> register({
    required String username,
    required String email,
    required String password,
  }) async {
    loading = true;
    error = null;
    notifyListeners();
    try {
      // The account is useless without its keys, so first check they can be kept.
      await storage.ensureKeysCanBeSaved();
      final keySet = generateKeySet();
      final data = await api.register(
        username: username,
        email: email,
        password: password,
        publicKeys: keySet.map((k) => k.publicKey).toList(),
      );
      _newKeySet = keySet;
      final token = data['token'] as String;
      final newUser = QcUser.fromJson(data['user'] as Map<String, dynamic>);
      try {
        await storage.addKeySetToRing(newUser.id, keySet);
      } on KeyringUnavailableException catch (e) {
        // The next page still lets the user save these keys to a file.
        debugPrint('register: keys not stored: ${e.cause}');
      }
      await storage.saveSession(token, newUser.toJson(), data['sessionId'] as String?);
      notice = null;
      user = newUser;
      await refreshKeyring();
      _connectSocket(token);
      return true;
    } on ApiException catch (e) {
      error = _friendlyRegister(e);
    } on KeyringUnavailableException {
      error = "This phone's secure storage isn't responding, so your encryption keys couldn't be kept safe. "
          'Restart the app and try again.';
    } catch (e, st) {
      debugPrint('register failed: $e\n$st');
      error = 'Something went wrong while creating your account. Please try again.';
    } finally {
      loading = false;
      notifyListeners();
    }
    return false;
  }

  Future<bool> login({
    required String email,
    required String password,
    bool rememberMe = true,
  }) {
    return _signIn(() async {
      pending2faTempToken = null;
      final data = await api.login(
        email: email,
        password: password,
        deviceLabel: AppConfig.deviceLabel(),
        rememberMe: rememberMe,
      );
      if (data['requires2fa'] == true) {
        pending2faTempToken = data['tempToken'] as String?;
        pending2faRememberMe = data['rememberMe'] != false;
        return false;
      }
      await _acceptSession(data);
      return true;
    }, _friendlyLogin);
  }

  Future<bool> verify2fa(String code) {
    return _signIn(() async {
      final temp = pending2faTempToken;
      if (temp == null) return false;
      final data = await api.verify2fa(
        tempToken: temp,
        token: code,
        deviceLabel: AppConfig.deviceLabel(),
        rememberMe: pending2faRememberMe,
      );
      pending2faTempToken = null;
      await _acceptSession(data);
      return true;
    }, (e) => e.message);
  }

  Future<bool> _signIn(Future<bool> Function() attempt, String Function(ApiException) describe) async {
    loading = true;
    error = null;
    notifyListeners();
    try {
      return await attempt();
    } on ApiException catch (e) {
      error = describe(e);
    } catch (e, st) {
      debugPrint('sign-in failed: $e\n$st');
      error = 'Something went wrong while signing in. Please try again.';
    } finally {
      loading = false;
      notifyListeners();
    }
    return false;
  }

  /// Other accounts' keys stay on the phone: they can't be recovered, and their
  /// owner may sign in here again.
  Future<void> _acceptSession(Map<String, dynamic> data) async {
    final token = data['token'] as String;
    final loggedIn = QcUser.fromJson(data['user'] as Map<String, dynamic>);
    await storage.saveSession(token, loggedIn.toJson(), data['sessionId'] as String?);
    notice = null;
    user = loggedIn;
    await refreshKeyring();
    _connectSocket(token);
  }

  /// Saves the account's current keys on this phone. [secretKeys] may come from
  /// a `keys.txt` or a backup, and must include every key the account uses now.
  Future<void> importKeys(List<String> secretKeys) async {
    if (user == null) throw StateError('Not signed in');
    if (secretKeys.isEmpty) throw ApiException("That file doesn't contain any QuantumChat keys.");
    await refreshUser();
    final account = user;
    if (account == null) throw ApiException('Your session has ended. Please sign in again.');
    final published = account.publicKeys.map((k) => k.toLowerCase()).toSet();
    final keySet = [
      for (final secret in secretKeys) KeyPairHex(publicKey: derivePublicKey(secret).toLowerCase(), secretKey: secret),
    ].where((k) => published.contains(k.publicKey)).toList();
    if (keySet.isEmpty) {
      throw ApiException(
        'These keys belong to another account, or were replaced after they were saved.',
      );
    }
    if (keySet.map((k) => k.publicKey).toSet().length < published.length) {
      throw ApiException('Some of your ${published.length} keys are missing from this file.');
    }
    await storage.addKeySetToRing(account.id, keySet);
    await refreshKeyring();
  }

  /// Restores the keys from the passphrase-protected backup kept on the server.
  Future<void> restoreFromVault(String passphrase) async {
    final record = await api.getKeyVault();
    if (record == null) throw ApiException("This account doesn't have a backup yet.");
    await importKeys(await openKeyVault(passphrase, record));
  }

  /// Backs the keys up to the server, encrypted with [passphrase]. Works with
  /// the website's "Encrypted Key Vault" in both directions.
  Future<void> backUpToVault(String passphrase) async {
    final keys = await currentSecretKeys();
    if (keys.isEmpty) throw ApiException('There are no keys on this phone to back up.');
    await api.putKeyVault(await sealKeyVault(passphrase, keys));
  }

  /// The secret keys the signed-in account uses now.
  Future<List<String>> currentSecretKeys() async {
    final u = user;
    if (u == null) return const [];
    try {
      final keys = await storage.getCurrentKeySet(u.id, publishedKeys: u.publicKeys);
      if (keys.isNotEmpty) return keys.map((k) => k.secretKey).toList();
    } on KeyringUnavailableException {
      if (_newKeySet == null) rethrow;
    }
    return _newKeySet?.map((k) => k.secretKey).toList() ?? const [];
  }

  /// Replaces the account's keys everywhere. Messages sealed to the old keys
  /// stay unreadable on devices that don't hold those keys.
  Future<void> regenerateKeys() async {
    final u = user;
    if (u == null) throw StateError('Not signed in');
    final keySet = generateKeySet();
    // Saved before publishing: the account must never use keys nobody holds.
    await storage.addKeySetToRing(u.id, keySet);
    final updated = await api.updatePublicKeys(keySet.map((k) => k.publicKey).toList());
    _newKeySet = keySet;
    user = updated;
    await storage.saveSession(storage.getToken()!, updated.toJson());
    await refreshKeyring();
  }

  /// Ends the session on this phone. Encryption keys stay in secure storage, so
  /// signing in again doesn't need `keys.txt`.
  Future<void> logout({String? notice}) async {
    storage.clearSession();
    storage.forgetCachedKeys();
    AvatarCache.instance.clear();
    socket.disconnect();
    user = null;
    keyring = KeyringStatus.unknown;
    _newKeySet = null;
    pending2faTempToken = null;
    error = null;
    this.notice = notice;
    notifyListeners();
  }

  void updateUser(QcUser next) {
    // A late reply must not bring back an account that signed out.
    if (user?.id != next.id) return;
    user = next;
    unawaited(storage.saveSession(storage.getToken() ?? '', next.toJson()));
    notifyListeners();
  }

  void clearError() {
    if (error == null) return;
    error = null;
    notifyListeners();
  }

  void cancel2fa() {
    pending2faTempToken = null;
    error = null;
    notifyListeners();
  }

  String _friendlyLogin(ApiException e) {
    if (e.status == 429) {
      return "You've made too many attempts. Take a breather and try again in a minute.";
    }
    if (e.status == 401 || e.message.toLowerCase().contains('invalid email or password')) {
      return 'Incorrect email or password.';
    }
    if (e.status != null && e.status! >= 500) {
      return 'Our servers are experiencing an issue. Please try again in a few moments.';
    }
    return e.message;
  }

  String _friendlyRegister(ApiException e) {
    if (e.status == 429) {
      return "You've made too many attempts. Take a breather and try again in a minute.";
    }
    if (e.status == 409 || e.message.toLowerCase().contains('already in use')) {
      return 'That username or email is already associated with an account.';
    }
    if (e.message.toLowerCase().contains('password must be at least 8')) {
      return 'Your password must be at least 8 characters long.';
    }
    return e.message;
  }
}
