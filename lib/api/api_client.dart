import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import '../crypto/key_storage.dart';
import '../crypto/key_vault.dart';
import '../crypto/qc_crypto.dart';
import '../models/models.dart';
import '../utils/mime.dart';

/// Every failure, including being offline, surfaces as an [ApiException] with
/// a message that can be shown to the user.
class ApiClient {
  ApiClient({required this.baseUrl, required this.storage, this.onSessionExpired, http.Client? client})
      : _client = client ?? http.Client();

  String baseUrl;
  final KeyStorage storage;

  /// Called when the server no longer accepts the current session.
  final void Function()? onSessionExpired;

  /// Shared so requests reuse one connection instead of a new TLS handshake each.
  final http.Client _client;

  // Vercel cold starts + emulator networking often exceed 20s.
  static const _timeout = Duration(seconds: 45);
  static const _uploadTimeout = Duration(minutes: 3);
  static const _longestRateLimitWait = Duration(seconds: 30);

  /// Vercel rejects larger request bodies, so bigger files go up in pieces.
  static const _chunkSize = 4 * 1024 * 1024;

  /// 401s from the server's session check. Any other 401 is a wrong password
  /// or code and must not sign the user out.
  static const _sessionErrors = {
    'Missing authorization token',
    'User not found',
    'Session revoked or invalid',
    'Invalid or expired token',
  };

  Uri _uri(String path, [Map<String, String>? query]) {
    final root = baseUrl.replaceAll(RegExp(r'/$'), '');
    return Uri.parse('$root$path').replace(queryParameters: query);
  }

  Map<String, String> _headers({bool json = true}) {
    final headers = <String, String>{};
    if (json) headers['Content-Type'] = 'application/json';
    final token = storage.getToken();
    if (token != null && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    return headers;
  }

  /// [build] makes a new request for each attempt, because one can only be sent once.
  Future<http.Response> _send(
    http.BaseRequest Function() build, {
    Duration timeout = _timeout,
    bool waitOutRateLimit = true,
  }) async {
    for (var attempt = 0;; attempt++) {
      final request = build();
      final http.Response res;
      try {
        res = await _exchange(request).timeout(timeout);
      } on TimeoutException {
        throw ApiException('The server took too long to answer. Please try again.');
      } on Exception catch (e) {
        if (e is! IOException && e is! http.ClientException) rethrow;
        // A kept-alive connection may have died while the app was in the background.
        if (request.method == 'GET' && attempt == 0) continue;
        throw ApiException("Can't reach the server. Check your internet connection and try again.");
      }
      // The server turned the request away unprocessed, so sending it again is safe.
      if (res.statusCode == 429 && waitOutRateLimit && attempt < 2) {
        final seconds = int.tryParse(res.headers['retry-after'] ?? res.headers['ratelimit-reset'] ?? '') ?? 5;
        final wait = Duration(seconds: seconds, milliseconds: 300 + math.Random().nextInt(700));
        if (wait <= _longestRateLimitWait) {
          await Future<void>.delayed(wait);
          continue;
        }
      }
      final sentAuth = request.headers['Authorization'];
      if (res.statusCode == 401 &&
          sentAuth != null &&
          sentAuth == _headers()['Authorization'] &&
          _sessionErrors.contains(_errorText(res))) {
        onSessionExpired?.call();
      }
      return res;
    }
  }

  Future<http.Response> _exchange(http.BaseRequest request) async =>
      http.Response.fromStream(await _client.send(request));

  Future<http.Response> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
    bool json = true,
    bool waitOutRateLimit = true,
  }) {
    return _send(
      () {
        final request = http.Request(method, _uri(path, query))..headers.addAll(_headers(json: json));
        if (body != null) request.body = jsonEncode(body);
        return request;
      },
      waitOutRateLimit: waitOutRateLimit,
    );
  }

  Future<dynamic> _multipart(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, String> fields = const {},
    String fileField = 'file',
    Uint8List? bytes,
    String filename = 'file',
    String? mimetype,
  }) async {
    final res = await _send(
      () {
        final request = http.MultipartRequest(method, _uri(path, query))
          ..headers.addAll(_headers(json: false))
          ..fields.addAll(fields);
        if (bytes != null) {
          request.files.add(http.MultipartFile.fromBytes(
            fileField,
            bytes,
            filename: filename,
            // The server checks this type and refuses photos sent without one.
            contentType: MediaType.parse(mimetype ?? mimeTypeFor(filename, bytes: bytes)),
          ));
        }
        return request;
      },
      timeout: _uploadTimeout,
    );
    return _decode(res);
  }

  static dynamic _json(http.Response res) {
    try {
      return jsonDecode(res.body);
    } catch (_) {
      return null;
    }
  }

  static String? _errorText(http.Response res) {
    final body = _json(res);
    if (body is! Map) return null;
    final data = body['data'];
    final error = body['error'] ?? (data is Map ? data['reason'] : null);
    return error is String && error.isNotEmpty ? error : null;
  }

  static String _fallbackError(int status) {
    if (status == 413) return 'That file is too large for the server.';
    if (status == 429) return 'The server is busy. Please try again in a minute.';
    if (status >= 500) return 'The server had a problem. Please try again in a few moments.';
    return 'The request failed ($status).';
  }

  dynamic _decode(http.Response res) {
    final body = _json(res);
    if (res.statusCode >= 400 || (body is Map && body['success'] == false)) {
      throw ApiException(
        _errorText(res) ?? _fallbackError(res.statusCode),
        status: res.statusCode,
        code: body is Map ? body['code']?.toString() : null,
      );
    }
    if (body == null && res.body.trim().isNotEmpty) {
      throw ApiException("The server address in Settings doesn't point to a QuantumChat server.");
    }
    return body ?? const <String, dynamic>{};
  }

  Future<dynamic> get(String path, {Map<String, String>? query}) async =>
      _decode(await _request('GET', path, query: query));

  Future<dynamic> post(String path, [Map<String, dynamic>? body]) async =>
      _decode(await _request('POST', path, body: body));

  Future<dynamic> patch(String path, [Map<String, dynamic>? body]) async =>
      _decode(await _request('PATCH', path, body: body));

  Future<dynamic> put(String path, [Map<String, dynamic>? body]) async =>
      _decode(await _request('PUT', path, body: body));

  Future<dynamic> delete(String path, {Map<String, String>? query}) async =>
      _decode(await _request('DELETE', path, query: query));

  /// Downloads a file. Returns null only when the server says it doesn't exist.
  Future<Uint8List?> getBytes(String path) async {
    final res = await _request('GET', path, json: false);
    if (res.statusCode == 404 || res.statusCode == 410) return null;
    if (res.statusCode >= 400) _decode(res);
    return res.bodyBytes;
  }

  Future<Map<String, dynamic>> register({
    required String username,
    required String email,
    required String password,
    required List<String> publicKeys,
  }) async {
    final body = _decode(await _request(
      'POST',
      '/auth/register',
      body: {
        'username': username,
        'email': email,
        'password': password,
        'publicKeys': publicKeys,
      },
      waitOutRateLimit: false,
    ));
    return body['data'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> login({
    required String email,
    required String password,
    required String deviceLabel,
    bool rememberMe = true,
  }) async {
    final body = _decode(await _request(
      'POST',
      '/auth/login',
      body: {
        'email': email,
        'password': password,
        'deviceLabel': deviceLabel,
        'rememberMe': rememberMe,
      },
      waitOutRateLimit: false,
    ));
    return body['data'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> verify2fa({
    required String tempToken,
    required String token,
    required String deviceLabel,
    bool rememberMe = true,
  }) async {
    final body = await post('/auth/2fa/verify', {
      'tempToken': tempToken,
      'token': token,
      'deviceLabel': deviceLabel,
      'rememberMe': rememberMe,
    });
    return body['data'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> me() async {
    final body = await get('/auth/me');
    return body['data'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> forgotPassword(String email) async {
    final body = await post('/auth/forgot-password', {'email': email});
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> resendVerification() async {
    final body = await post('/auth/resend-verification');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<void> changePassword({required String currentPassword, required String newPassword}) async {
    await post('/auth/change-password', {
      'currentPassword': currentPassword,
      'newPassword': newPassword,
    });
  }

  Future<List<QcUser>> listUsers({String q = '', String? cursor}) async {
    final query = <String, String>{'limit': '100'};
    if (q.isNotEmpty) query['q'] = q;
    if (cursor != null) query['cursor'] = cursor;
    final body = await get('/users', query: query);
    final data = body['data'] as List<dynamic>? ?? [];
    return data.map((e) => QcUser.fromJson(e as Map<String, dynamic>)).toList();
  }

  /// Loads every user page (for inbox) so friends aren't cut off by pagination.
  Future<List<QcUser>> listAllUsers({String q = ''}) async {
    final all = <QcUser>[];
    String? cursor;
    var guard = 0;
    while (guard < 50) {
      guard++;
      final query = <String, String>{'limit': '100'};
      if (q.isNotEmpty) query['q'] = q;
      if (cursor != null) query['cursor'] = cursor;
      final body = await get('/users', query: query);
      final data = body['data'] as List<dynamic>? ?? [];
      all.addAll(data.map((e) => QcUser.fromJson(e as Map<String, dynamic>)));
      final meta = body['meta'] as Map<String, dynamic>?;
      final hasMore = meta?['hasMore'] == true;
      final next = meta?['nextCursor']?.toString();
      if (!hasMore || next == null || next.isEmpty) break;
      cursor = next;
    }
    return all;
  }

  Future<QcUser> getUser(String id) async {
    final body = await get('/users/$id');
    return QcUser.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<Map<String, dynamic>> getMyPublicKeys() async {
    final body = await get('/users/me/public-keys');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  /// The account's passphrase-protected key backup, or null if it has none.
  Future<KeyVaultRecord?> getKeyVault() async {
    try {
      final body = await get('/users/me/vault');
      return KeyVaultRecord.fromJson(body['data'] as Map<String, dynamic>);
    } on ApiException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  Future<void> putKeyVault(KeyVaultRecord record) async => put('/users/me/vault', record.toJson());

  Future<QcUser> updatePublicKeys(List<String> publicKeys) async {
    final body = await patch('/users/me/public-keys', {'publicKeys': publicKeys});
    return QcUser.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<QcUser> updateProfile(Map<String, dynamic> payload) async {
    final body = await patch('/users/me', payload);
    return QcUser.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<QcUser> updatePrivacy(Map<String, dynamic> payload) async {
    final body = await patch('/users/me/privacy', payload);
    return QcUser.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<List<QcUser>> listFriends() async {
    final body = await get('/users/friends');
    final data = body['data'] as List<dynamic>? ?? [];
    return data.map((e) => QcUser.fromJson(Map<String, dynamic>.from(e as Map))).toList();
  }

  /// Discoverable people who are not already friends (website Friends → Discover).
  Future<List<QcUser>> discoverUsers({String q = ''}) async {
    final query = <String, String>{};
    if (q.trim().isNotEmpty) query['q'] = q.trim();
    final body = await get('/users/discover', query: query.isEmpty ? null : query);
    final data = body['data'] as List<dynamic>? ?? [];
    return data.map((e) => QcUser.fromJson(Map<String, dynamic>.from(e as Map))).toList();
  }

  Future<List<FriendRequest>> friendRequestsIncoming() async {
    final body = await get('/users/friend-requests');
    final data = body['data'];
    List<dynamic> list = [];
    if (data is List) {
      list = data;
    } else if (data is Map) {
      list = data['incoming'] as List<dynamic>? ?? [];
    }
    return list.map((e) => FriendRequest.fromJson(Map<String, dynamic>.from(e as Map))).toList();
  }

  Future<List<Map<String, dynamic>>> friendRequests() async {
    final body = await get('/users/friend-requests');
    final data = body['data'];
    if (data is List) {
      return data.cast<Map<String, dynamic>>();
    }
    if (data is Map) {
      return [
        ...(data['incoming'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>(),
      ];
    }
    return [];
  }

  Future<void> sendFriendRequest(String userId) async {
    await post('/users/friend-requests', {'to': userId});
  }

  Future<void> acceptFriendRequest(String id) async {
    await post('/users/friend-requests/$id/accept');
  }

  Future<void> declineFriendRequest(String id) async {
    await post('/users/friend-requests/$id/decline');
  }

  Future<Map<String, dynamic>?> lookupContact({String? email, String? phone}) async {
    final query = <String, String>{};
    if (email != null && email.trim().isNotEmpty) query['email'] = email.trim().toLowerCase();
    if (phone != null && phone.trim().isNotEmpty) query['phone'] = phone.trim();
    if (query.isEmpty) {
      throw ApiException('Provide an email or phone number');
    }
    final body = await get('/users/lookup', query: query);
    return body['data'] as Map<String, dynamic>?;
  }

  Future<List<QcUser>> listBlocked() async {
    final body = await get('/users/me/blocked');
    final data = body['data'] as List<dynamic>? ?? [];
    return data.map((e) => QcUser.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<void> blockUser(String id) async => post('/users/$id/block');
  Future<void> unblockUser(String id) async => delete('/users/$id/block');

  Future<void> removeFriend(String userId) async => delete('/users/friends/$userId');

  Future<QcUser> muteChat({String? peerId, String? groupId, String duration = 'always'}) async {
    final body = await post('/users/me/mute', {
      if (peerId != null) 'peerId': peerId,
      if (groupId != null) 'groupId': groupId,
      'duration': duration,
    });
    return QcUser.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<QcUser> unmuteChat({String? peerId, String? groupId}) async {
    final body = await post('/users/me/unmute', {
      if (peerId != null) 'peerId': peerId,
      if (groupId != null) 'groupId': groupId,
    });
    return QcUser.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<void> clearChat({
    String? peerId,
    String? groupId,
    List<String> scopes = const ['all'],
  }) async {
    await post('/users/me/clear-chat', {
      if (peerId != null) 'peerId': peerId,
      if (groupId != null) 'groupId': groupId,
      'scopes': scopes,
    });
  }

  /// Empty [restoreEntries] = full undo of clear watermarks for that chat.
  Future<Map<String, dynamic>> undoClearChat({
    String? peerId,
    String? groupId,
    List<dynamic> restoreEntries = const [],
  }) async {
    final body = await post('/users/me/clear-chat/undo', {
      if (peerId != null) 'peerId': peerId,
      if (groupId != null) 'groupId': groupId,
      'restoreEntries': restoreEntries,
    });
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<QcUser> uploadAvatar(Uint8List bytes, {String filename = 'avatar.jpg'}) async {
    final body = await _multipart('POST', '/users/me/avatar', fileField: 'avatar', bytes: bytes, filename: filename);
    return QcUser.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<void> deleteAvatar() async => delete('/users/me/avatar');

  Future<Map<String, dynamic>> setup2fa() async {
    final body = await post('/auth/2fa/setup');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<QcUser> enable2fa(String token) async {
    final body = await post('/auth/2fa/enable', {'token': token});
    final data = body['data'] as Map<String, dynamic>;
    return QcUser.fromJson(data['user'] as Map<String, dynamic>);
  }

  Future<QcUser> disable2fa({required String password, required String token}) async {
    final body = await post('/auth/2fa/disable', {'password': password, 'token': token});
    final data = body['data'] as Map<String, dynamic>;
    return QcUser.fromJson(data['user'] as Map<String, dynamic>);
  }

  Future<List<QcGroup>> listGroups({String q = ''}) async {
    final query = <String, String>{'limit': '50'};
    if (q.isNotEmpty) query['q'] = q;
    final body = await get('/groups', query: query);
    final data = body['data'] as List<dynamic>? ?? [];
    return data.map((e) => QcGroup.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<QcGroup> getGroup(String id) async {
    final body = await get('/groups/$id');
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<QcGroup> createGroup({
    required String name,
    String description = '',
    List<String> memberIds = const [],
    String visibility = 'private',
    String? joinPolicy,
  }) async {
    final body = await post('/groups', {
      'name': name,
      'description': description,
      'memberIds': memberIds,
      'visibility': visibility,
      if (visibility == 'public') 'joinPolicy': joinPolicy == 'request' ? 'request' : 'open',
    });
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<QcGroup> addGroupMembers(String groupId, List<String> memberIds) async {
    final body = await post('/groups/$groupId/members', {'memberIds': memberIds});
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<QcGroup?> removeGroupMember(String groupId, String memberId) async {
    final body = await delete('/groups/$groupId/members/$memberId');
    final data = body['data'];
    if (data is Map && data['deleted'] == true) return null;
    return QcGroup.fromJson(Map<String, dynamic>.from(data as Map));
  }

  Future<void> leaveGroup(String groupId, String myId) async {
    await delete('/groups/$groupId/members/$myId');
  }

  Future<QcGroup> setGroupInvite({
    required String groupId,
    bool enabled = true,
    bool rotate = false,
  }) async {
    final body = await post('/groups/$groupId/invite', {
      'enabled': enabled,
      'rotate': rotate,
    });
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<void> deleteGroup(String groupId) async {
    await delete('/groups/$groupId');
  }

  Future<List<Map<String, dynamic>>> getConversation(String userId, {String? before}) async {
    final query = <String, String>{'limit': '50'};
    if (before != null) query['before'] = before;
    final body = await get('/messages/$userId', query: query);
    return (body['data'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> sendMessage(Map<String, dynamic> payload) async {
    final body = await post('/messages', payload);
    return body['data'] as Map<String, dynamic>;
  }

  /// Persist a signed QuantumAI reply into the DM history (website parity).
  Future<Map<String, dynamic>> publishQuantumAiResponse({
    required String content,
    required String contentHash,
    required String requestId,
    required String receipt,
    String? model,
  }) async {
    final body = await post('/messages/quantum-ai-response', {
      'content': content,
      'contentHash': contentHash,
      'requestId': requestId,
      'receipt': receipt,
      if (model != null && model.isNotEmpty) 'model': model,
    });
    return body['data'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> editMessage(String id, Map<String, dynamic> payload) async {
    final body = await patch('/messages/$id', payload);
    return body['data'] as Map<String, dynamic>;
  }

  Future<void> deleteMessage(String id, {bool forEveryone = false}) async {
    await delete('/messages/$id', query: forEveryone ? const {'forEveryone': 'true'} : null);
  }

  Future<Map<String, dynamic>> getMessageInfo(String id) async {
    final body = await get('/messages/$id/info');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<void> markRead(String userId) async {
    await post('/messages/$userId/read');
  }

  Future<void> markGroupRead(String groupId) async {
    await post('/groups/$groupId/messages/read');
  }

  Future<void> markVoiceListened(String messageId) async {
    await post('/messages/$messageId/listened');
  }

  /// Returns `{messages: [...], entries: [{messageId, markedAt}]}`.
  Future<Map<String, dynamic>> getImportantMessages() async {
    final body = await get('/messages/important');
    return Map<String, dynamic>.from(body['data'] as Map? ?? const {});
  }

  Future<void> markImportant(String messageId) async {
    await post('/messages/$messageId/important');
  }

  Future<void> unmarkImportant(String messageId) async {
    await delete('/messages/$messageId/important');
  }

  Future<Map<String, dynamic>> reactToMessage(String id, Map<String, dynamic> payload) async {
    final body = await post('/messages/$id/reactions', payload);
    return body['data'] as Map<String, dynamic>;
  }

  Future<List<Map<String, dynamic>>> getGroupMessages(String groupId, {String? before}) async {
    final query = <String, String>{'limit': '50'};
    if (before != null) query['before'] = before;
    final body = await get('/groups/$groupId/messages', query: query);
    return (body['data'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> sendGroupMessage(String groupId, Map<String, dynamic> payload) async {
    final body = await post('/groups/$groupId/messages', payload);
    return body['data'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> votePoll(String messageId, int optionIndex) async {
    final body = await post('/groups/messages/$messageId/poll-vote', {
      'optionIndex': optionIndex,
    });
    return body['data'] as Map<String, dynamic>;
  }

  /// Messages since [since]. Pass the returned cursor next time: it comes from
  /// the server's clock, so a wrong phone clock can't skip messages.
  Future<({List<Map<String, dynamic>> rows, String? cursor, bool hasMore})> syncMessages({String? since}) async {
    final body = await get('/messages/sync', query: since == null ? null : {'since': since});
    final meta = body['meta'] as Map? ?? const {};
    return (
      rows: (body['data'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>(),
      cursor: meta['cursor']?.toString(),
      hasMore: meta['hasMore'] == true,
    );
  }

  /// Stands in for the realtime socket: reports what this user is doing and
  /// returns who is online and typing.
  Future<Map<String, dynamic>> presenceHeartbeat({
    String? typingTo,
    String? typingGroupId,
    String? watchPeerId,
    String? watchGroupId,
  }) async {
    final body = await post('/presence/heartbeat', {
      if (typingTo != null) 'typingTo': typingTo,
      if (typingGroupId != null) 'typingGroupId': typingGroupId,
      if (watchPeerId != null) 'watchPeerId': watchPeerId,
      if (watchGroupId != null) 'watchGroupId': watchGroupId,
    });
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<List<Map<String, dynamic>>> searchGifs(String q) async {
    final body = await get('/gifs/search', query: {'q': q});
    final data = body['data'];
    if (data is List) return data.cast<Map<String, dynamic>>();
    if (data is Map && data['results'] is List) {
      return (data['results'] as List).cast<Map<String, dynamic>>();
    }
    return [];
  }

  Future<List<StoryItem>> listStories() async {
    final body = await get('/stories');
    final data = body['data'] as List<dynamic>? ?? [];
    return data.map((e) => StoryItem.fromJson(Map<String, dynamic>.from(e as Map))).toList();
  }

  Future<StoryItem> createStory({
    required Uint8List bytes,
    required String filename,
    String mimetype = 'image/jpeg',
    String mediaType = 'image',
    String status = 'published',
    String? publishAt,
    String? caption,
    int? ttlMs,
    bool allowReplies = true,
  }) async {
    final body = await _multipart(
      'POST',
      '/stories',
      fields: {
        'sealed': 'false',
        'mediaType': mediaType,
        'mimetype': mimetype,
        'status': status,
        'allowReplies': '$allowReplies',
        if (publishAt != null && publishAt.isNotEmpty) 'publishAt': publishAt,
        if (caption != null && caption.isNotEmpty) 'caption': caption,
        if (ttlMs != null) 'ttlMs': '$ttlMs',
      },
      bytes: bytes,
      filename: filename,
      mimetype: mimetype,
    );
    return StoryItem.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<Uint8List?> getStoryMedia(String id) async => getBytes('/stories/$id/media');

  Future<void> markStoryViewed(String id) async => post('/stories/$id/view');

  Future<void> deleteStory(String id) async => delete('/stories/$id');

  /// Story reactions are sealed DMs (`type: story_reaction`), not a /stories/:id/react route.
  /// Prefer [ChatController.sendStoryReaction].

  Future<List<StoryItem>> listStoryDrafts() async {
    final body = await get('/stories/mine/drafts');
    final data = body['data'] as List<dynamic>? ?? [];
    return data.map((e) => StoryItem.fromJson(Map<String, dynamic>.from(e as Map))).toList();
  }

  Future<List<StoryItem>> listStoryArchive() async {
    final body = await get('/stories/mine/archive');
    final data = body['data'] as List<dynamic>? ?? [];
    return data.map((e) => StoryItem.fromJson(Map<String, dynamic>.from(e as Map))).toList();
  }

  Future<StoryItem> publishStory(String id) async {
    final body = await post('/stories/$id/publish');
    return StoryItem.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<StoryItem> updateStory(String id, Map<String, dynamic> payload) async {
    final body = await patch('/stories/$id', payload);
    return StoryItem.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<List<Map<String, dynamic>>> getStoryViewers(String id) async {
    final body = await get('/stories/$id/viewers');
    final data = body['data'];
    if (data is List) return data.cast<Map<String, dynamic>>();
    if (data is Map && data['viewers'] is List) {
      return (data['viewers'] as List).cast<Map<String, dynamic>>();
    }
    return [];
  }

  Future<StoryItem> reshareStory(String id) async {
    final body = await post('/stories/$id/reshare');
    return StoryItem.fromJson(body['data'] as Map<String, dynamic>);
  }

  // ── Chat themes ──

  Future<Map<String, dynamic>> fetchThemeCatalog() async {
    final body = await get('/chat-themes/presets');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> fetchChatTheme(String peerId) async {
    final body = await get('/chat-themes/$peerId');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> saveChatTheme(String peerId, Map<String, dynamic> payload) async {
    final body = await put('/chat-themes/$peerId', payload);
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> resetChatTheme(String peerId) async {
    final body = await delete('/chat-themes/$peerId');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> fetchGroupChatTheme(String groupId) async {
    final body = await get('/chat-themes/group/$groupId');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> saveGroupChatTheme(String groupId, Map<String, dynamic> payload) async {
    final body = await put('/chat-themes/group/$groupId', payload);
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> resetGroupChatTheme(String groupId) async {
    final body = await delete('/chat-themes/group/$groupId');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  // ── Highlights ──

  Future<List<HighlightItem>> listHighlights({String? userId}) async {
    final query = <String, String>{};
    if (userId != null && userId.isNotEmpty) query['userId'] = userId;
    final body = await get('/highlights', query: query.isEmpty ? null : query);
    final data = body['data'] as List<dynamic>? ?? [];
    return data.map((e) => HighlightItem.fromJson(Map<String, dynamic>.from(e as Map))).toList();
  }

  Future<HighlightItem> createHighlight({required String name}) async {
    final body = await _multipart('POST', '/highlights', fields: {'name': name});
    return HighlightItem.fromJson(body['data'] as Map<String, dynamic>);
  }

  /// Backend requires a media file; [sourceStoryId] is optional metadata.
  Future<HighlightItem> addHighlightItem({
    required String highlightId,
    required Uint8List bytes,
    required String filename,
    String mimetype = 'image/jpeg',
    String? sourceStoryId,
    String? caption,
    String? mediaType,
  }) async {
    final body = await _multipart(
      'POST',
      '/highlights/$highlightId/items',
      fields: {
        if (sourceStoryId != null) 'sourceStoryId': sourceStoryId,
        if (caption != null) 'caption': caption,
        if (mediaType != null) 'mediaType': mediaType,
      },
      bytes: bytes,
      filename: filename,
      mimetype: mimetype,
    );
    return HighlightItem.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<void> deleteHighlight(String id) async => delete('/highlights/$id');

  Future<Uint8List?> getHighlightCover(String id) async => getBytes('/highlights/$id/cover');

  // ── Device link ──

  Future<Map<String, dynamic>> createDeviceLinkRequest() async {
    final body = await post('/users/me/sessions/link');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> approveDeviceLink(String linkId) async {
    final body = await post('/users/me/sessions/link/approve', {'linkId': linkId});
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> rejectDeviceLink(String linkId) async {
    final body = await post('/users/me/sessions/link/reject', {'linkId': linkId});
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> sendDeviceLinkEmail({required String linkId, required String token}) async {
    final body = await post('/users/me/sessions/link/email', {'linkId': linkId, 'token': token});
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  /// Unauthenticated — new device verifying a scanned QR.
  Future<Map<String, dynamic>> verifyDeviceLink({
    required String linkId,
    required String token,
    String deviceLabel = 'Mobile',
  }) async {
    final body = await post('/users/sessions/link/verify', {
      'linkId': linkId,
      'token': token,
      'deviceLabel': deviceLabel,
      'deviceInfo': {'userAgent': 'QuantumChat Flutter', 'label': deviceLabel},
    });
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> pollDeviceLinkStatus({
    required String linkId,
    required String token,
  }) async {
    final body = await post('/users/sessions/link/status', {'linkId': linkId, 'token': token});
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> claimDeviceLinkSession({
    required String linkId,
    required String token,
  }) async {
    final body = await post('/users/sessions/link/claim', {'linkId': linkId, 'token': token});
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  /// Init → put bytes → finalize (website-compatible attachment upload).
  Future<Map<String, dynamic>> uploadDmAttachment({
    required String recipientId,
    required String filename,
    required String mimetype,
    required SealedFileBytes forRecipient,
    required SealedFileBytes forSender,
  }) async {
    final init = await post('/attachments/init', {
      'recipientId': recipientId,
      'filename': filename,
      'mimetype': mimetype,
      'size': forRecipient.cipherBytes.length,
      'nonce': forRecipient.nonce,
      'ephemeralPublicKey': forRecipient.ephemeralPublicKey,
      'targetPublicKey': forRecipient.targetPublicKey,
      'forSenderNonce': forSender.nonce,
      'forSenderEphemeralPublicKey': forSender.ephemeralPublicKey,
      'forSenderTargetPublicKey': forSender.targetPublicKey,
    });
    final data = init['data'] as Map<String, dynamic>;
    final pendingUploadId = '${data['pendingUploadId']}';
    await _putAttachmentBytes(pendingUploadId, 'recipient', forRecipient.cipherBytes, filename);
    await _putAttachmentBytes(pendingUploadId, 'sender', forSender.cipherBytes, filename);
    final finalized = await post('/attachments/finalize', {'pendingUploadId': pendingUploadId});
    return finalized['data'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> uploadGroupAttachment({
    required String groupId,
    required String filename,
    required String mimetype,
    required SecretBoxSealed sealed,
  }) async {
    final init = await post('/attachments/init', {
      'groupId': groupId,
      'secretboxNonce': sealed.nonce,
      'filename': filename,
      'mimetype': mimetype,
      'size': sealed.cipherBytes.length,
    });
    final data = init['data'] as Map<String, dynamic>;
    final pendingUploadId = '${data['pendingUploadId']}';
    await _putAttachmentBytes(pendingUploadId, 'recipient', sealed.cipherBytes, filename);
    final finalized = await post('/attachments/finalize', {'pendingUploadId': pendingUploadId});
    return finalized['data'] as Map<String, dynamic>;
  }

  Future<void> _putAttachmentBytes(
    String pendingUploadId,
    String slot,
    Uint8List bytes,
    String filename,
  ) async {
    final base = '/attachments/pending/$pendingUploadId';
    if (bytes.length <= _chunkSize) {
      await _multipart(
        'PUT',
        '$base/bytes',
        query: {'slot': slot},
        bytes: bytes,
        filename: filename,
        // Encrypted, so the original file type says nothing about these bytes.
        mimetype: 'application/octet-stream',
      );
      return;
    }

    final total = (bytes.length / _chunkSize).ceil();
    var next = 0;
    Future<void> sendChunks() async {
      while (next < total) {
        final index = next++;
        final chunk = Uint8List.sublistView(
          bytes,
          index * _chunkSize,
          math.min((index + 1) * _chunkSize, bytes.length),
        );
        try {
          _decode(await _send(
            () => http.Request(
              'PUT',
              _uri('$base/chunk', {'slot': slot, 'chunkIndex': '$index', 'totalChunks': '$total'}),
            )
              ..headers.addAll({..._headers(json: false), 'Content-Type': 'application/octet-stream'})
              ..bodyBytes = chunk,
            timeout: _uploadTimeout,
          ));
        } catch (_) {
          next = total; // Stops the other senders too.
          rethrow;
        }
      }
    }

    await Future.wait([for (var i = 0; i < math.min(4, total); i++) sendChunks()]);
  }

  Future<Uint8List?> downloadAttachmentRaw(String id) async => getBytes('/attachments/$id/raw');

  /// Open a view-once message (atomic claim).
  Future<Map<String, dynamic>> openViewOnce(String messageId) async {
    final body = await post('/messages/$messageId/view-once');
    return body['data'] as Map<String, dynamic>;
  }

  /// Check if a message can be forwarded.
  Future<Map<String, dynamic>> checkForwardAllowed(String messageId) async {
    final body = await get('/messages/$messageId/forward-check');
    return body['data'] as Map<String, dynamic>;
  }

  /// Command Center hub mutation: `{action: add|update|remove|toggle, section: tasks|links|notes, ...}`.
  Future<QcGroup> updateCommandCenter(String groupId, Map<String, dynamic> payload) async {
    final body = await patch('/groups/$groupId/command-center', payload);
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  /// Pin a message in a group.
  Future<void> pinGroupMessage(String groupId, String messageId) async {
    await post('/groups/$groupId/pins/$messageId');
  }

  /// Unpin a message in a group.
  Future<void> unpinGroupMessage(String groupId, String messageId) async {
    await delete('/groups/$groupId/pins/$messageId');
  }

  String avatarUrl(String userId) => '${baseUrl.replaceAll(RegExp(r'/$'), '')}/users/$userId/avatar';

  // ── Group management ──

  Future<QcGroup> updateGroup(String groupId, Map<String, dynamic> payload) async {
    final body = await patch('/groups/$groupId', payload);
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<QcGroup> uploadGroupPhoto(String groupId, Uint8List bytes, {String filename = 'photo.jpg'}) async {
    final body = await _multipart('POST', '/groups/$groupId/photo', fileField: 'photo', bytes: bytes, filename: filename);
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<QcGroup> promoteAdmin(String groupId, String memberId) async {
    final body = await post('/groups/$groupId/admins/$memberId');
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<QcGroup> demoteAdmin(String groupId, String memberId) async {
    final body = await delete('/groups/$groupId/admins/$memberId');
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  // ── Notification settings ──

  Future<Map<String, dynamic>> getNotificationSettings() async {
    final body = await get('/users/me/notification-settings');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<Map<String, dynamic>> updateNotificationSettings(Map<String, dynamic> settings) async {
    final body = await put('/users/me/notification-settings', settings);
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  // ── Sessions ──

  Future<List<Map<String, dynamic>>> listSessions() async {
    final body = await get('/users/me/sessions');
    return (body['data'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>();
  }

  Future<void> revokeSession(String sessionId) async {
    await delete('/users/me/sessions/$sessionId');
  }

  // ── Language ──

  Future<void> updateLanguage(String languageCode) async {
    await patch('/users/me/language', {'language': languageCode});
  }

  // ── Reports ──

  Future<void> reportUser({required String userId, required String reason, String details = ''}) async {
    await post('/reports', {'userId': userId, 'reason': reason, 'details': details});
  }

  // ── Group invites ──

  Future<Map<String, dynamic>> previewInvite(String code) async {
    final body = await get('/groups/invite/${code.trim().toLowerCase()}');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<QcGroup> joinViaInvite(String code) async {
    final normalized = code.trim().toLowerCase();
    final body = await post('/groups/join/$normalized');
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  // ── Discover / public join ──

  Future<List<DiscoverGroup>> discoverGroups({String q = ''}) async {
    final query = <String, String>{'limit': '30'};
    if (q.isNotEmpty) query['q'] = q;
    final body = await get('/groups/discover', query: query);
    final data = body['data'] as List<dynamic>? ?? [];
    return data.map((e) => DiscoverGroup.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<QcGroup> joinPublicGroup(String groupId) async {
    final body = await post('/groups/$groupId/join');
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<Map<String, dynamic>> createJoinRequest(String groupId) async {
    final body = await post('/groups/$groupId/join-requests');
    return (body['data'] as Map<String, dynamic>?) ?? {};
  }

  Future<List<GroupJoinRequest>> listJoinRequests(String groupId) async {
    final body = await get('/groups/$groupId/join-requests');
    final data = body['data'] as List<dynamic>? ?? [];
    return data.map((e) => GroupJoinRequest.fromJson(e as Map<String, dynamic>)).toList();
  }

  Future<QcGroup> acceptJoinRequest(String groupId, String userId) async {
    final body = await post('/groups/$groupId/join-requests/$userId/accept');
    return QcGroup.fromJson(body['data'] as Map<String, dynamic>);
  }

  Future<void> rejectJoinRequest(String groupId, String userId) async {
    await post('/groups/$groupId/join-requests/$userId/reject');
  }

  // ── Live streams (metadata only — media is peer-to-peer) ──

  Future<LiveStreamInfo> startLive({required String title, required Map<String, dynamic> audience}) async {
    final body = await post('/live', {'title': title, 'audience': audience, 'record': false});
    return LiveStreamInfo.fromJson(Map<String, dynamic>.from(body['data']['stream'] as Map));
  }

  Future<List<LiveStreamInfo>> listLive() async {
    final body = await get('/live');
    final data = (body['data'] as Map?)?['streams'] as List<dynamic>? ?? [];
    return data.map((e) => LiveStreamInfo.fromJson(Map<String, dynamic>.from(e as Map))).toList();
  }

  Future<LiveStreamInfo> getLive(String id) async {
    final body = await get('/live/$id');
    return LiveStreamInfo.fromJson(Map<String, dynamic>.from(body['data']['stream'] as Map));
  }

  /// Returns `stream` plus `hostPublicKeys` for sealing signaling to the host.
  Future<Map<String, dynamic>> joinLive(String id) async {
    final body = await post('/live/$id/join');
    return Map<String, dynamic>.from(body['data'] as Map);
  }

  Future<void> leaveLive(String id) async => post('/live/$id/leave');

  Future<Map<String, dynamic>> heartbeatLive(String id, List<String> connectedViewerIds) async {
    final body = await post('/live/$id/heartbeat', {'connectedViewerIds': connectedViewerIds});
    return Map<String, dynamic>.from((body['data'] as Map?) ?? const {});
  }

  Future<void> removeLiveViewer(String id, String userId) async => post('/live/$id/remove', {'userId': userId});

  Future<void> endLive(String id) async => post('/live/$id/end');

  // ── Call-signal REST fallback (when the socket is unavailable, e.g. Vercel) ──

  Future<void> sendCallSignal({
    required String to,
    required String callId,
    required String event,
    required Map<String, dynamic> envelope,
  }) async {
    await post('/call-signals', {'to': to, 'callId': callId, 'event': event, 'envelope': envelope});
  }

  Future<Map<String, dynamic>> pollCallSignals({String? after}) async {
    final body = await get('/call-signals', query: after == null ? null : {'after': after});
    return Map<String, dynamic>.from((body['data'] as Map?) ?? const {});
  }
}
