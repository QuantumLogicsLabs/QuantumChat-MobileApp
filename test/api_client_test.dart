import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:quantumchat/api/api_client.dart';
import 'package:quantumchat/crypto/key_storage.dart';
import 'package:quantumchat/crypto/qc_crypto.dart';
import 'package:quantumchat/models/models.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late KeyStorage storage;
  var expired = 0;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'qc_token': 'token-1', 'qc_user': '{"id":"me"}'});
    storage = KeyStorage.forTesting();
    await storage.init();
    expired = 0;
  });

  ApiClient client(MockClientHandler handler) => ApiClient(
        baseUrl: 'https://server.test/api',
        storage: storage,
        client: MockClient(handler),
        onSessionExpired: () => expired++,
      );

  http.Response json(Object body, [int status = 200, Map<String, String> headers = const {}]) =>
      http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json', ...headers});

  Matcher fails(String message) => throwsA(isA<ApiException>().having((e) => e.message, 'message', contains(message)));

  test('being offline gives a readable error instead of an unhandled one', () async {
    var attempts = 0;
    final api = client((_) async {
      attempts++;
      throw const SocketException('no route');
    });
    await expectLater(api.get('/groups'), fails("Can't reach the server"));
    expect(attempts, 2, reason: 'a read is tried once more');
    attempts = 0;
    await expectLater(api.post('/messages'), fails("Can't reach the server"));
    expect(attempts, 1, reason: 'a send must not go out twice');
  });

  test('waits and tries again when the server says it is too busy', () async {
    var attempts = 0;
    final api = client((_) async {
      return ++attempts == 1
          ? json({'success': false, 'error': 'Too many requests'}, 429, {'retry-after': '0'})
          : json({'data': <Object>[]});
    });
    expect(await api.listFriends(), isEmpty);
    expect(attempts, 2);
  });

  test('a long wait or a login attempt is reported right away', () async {
    var attempts = 0;
    final api = client((_) async {
      attempts++;
      return json({'success': false, 'error': 'Too many attempts'}, 429, {'retry-after': '55'});
    });
    await expectLater(api.listFriends(), fails('Too many attempts'));
    await expectLater(api.login(email: 'a@b.c', password: 'x', deviceLabel: 'd'), fails('Too many attempts'));
    expect(attempts, 2);
  });

  test('only an ended session signs the user out, not a wrong password', () async {
    var error = 'Current password is incorrect';
    final api = client((_) async => json({'success': false, 'error': error}, 401));
    await expectLater(api.changePassword(currentPassword: 'a', newPassword: 'b'), fails('incorrect'));
    expect(expired, 0);
    error = 'Session revoked or invalid';
    await expectLater(api.me(), fails('Session revoked'));
    expect(expired, 1);
  });

  test('a web page or a crashed server gives a sensible message', () async {
    await expectLater(client((_) async => http.Response('<html>', 200)).me(), fails('server address in Settings'));
    await expectLater(client((_) async => http.Response('<html>', 502)).me(), fails('server had a problem'));
  });

  test('photos are sent with their real type, which the server requires', () async {
    late http.Request sent;
    final api = client((request) async {
      sent = request;
      return json({
        'data': {'id': 'me', 'username': 'me'},
      });
    });
    final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0]);
    await api.uploadAvatar(png, filename: 'photo');
    expect(latin1.decode(sent.bodyBytes), contains('content-type: image/png'));
    await api.uploadGroupPhoto('g', Uint8List(4), filename: 'photo.webp');
    expect(latin1.decode(sent.bodyBytes), contains('content-type: image/webp'));
  });

  test('large files go up in 4 MB pieces that add up to the original', () async {
    const mb = 1024 * 1024;
    final received = <String, Map<int, Uint8List>>{};
    final paths = <String>[];
    final api = client((request) async {
      paths.add('${request.method} ${request.url.path}');
      if (request.url.path.endsWith('/chunk')) {
        final q = request.url.queryParameters;
        expect(q['totalChunks'], '3');
        expect(request.headers['Content-Type'], 'application/octet-stream');
        (received[q['slot']!] ??= {})[int.parse(q['chunkIndex']!)] = request.bodyBytes;
      }
      return json({
        'data': {'pendingUploadId': 'up1', 'id': 'att1'},
      });
    });
    SealedFileBytes file(int seed) => SealedFileBytes(
          cipherBytes: Uint8List.fromList(List.generate(9 * mb, (i) => (i * 31 + seed) & 0xFF)),
          nonce: 'n',
          ephemeralPublicKey: 'e',
          targetPublicKey: 't',
        );
    final forRecipient = file(1);
    final forSender = file(2);
    await api.uploadDmAttachment(
      recipientId: 'peer',
      filename: 'clip.mp4',
      mimetype: 'video/mp4',
      forRecipient: forRecipient,
      forSender: forSender,
    );
    Uint8List joined(String slot) => Uint8List.fromList([for (var i = 0; i < 3; i++) ...received[slot]![i]!]);
    expect(joined('recipient'), forRecipient.cipherBytes);
    expect(joined('sender'), forSender.cipherBytes);
    expect(paths.first, 'POST /api/attachments/init');
    expect(paths.last, 'POST /api/attachments/finalize');
    expect(paths, hasLength(8));
  });
}
