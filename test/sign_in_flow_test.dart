import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:quantumchat/api/qc_socket.dart';
import 'package:quantumchat/app.dart';
import 'package:quantumchat/crypto/key_storage.dart';
import 'package:quantumchat/crypto/qc_crypto.dart';
import 'package:quantumchat/screens/landing_screen.dart';
import 'package:quantumchat/screens/login_screen.dart';
import 'package:quantumchat/screens/unlock_keys_screen.dart';
import 'package:quantumchat/state/auth_controller.dart';
import 'package:quantumchat/state/theme_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_secure_storage.dart';

void main() {
  late FakeSecureStorage phone;
  late KeyStorage storage;
  late AuthController auth;
  late List<KeyPairHex> accountKeys;

  /// Answers each `METHOD /path`; anything else is a 404.
  late Map<String, (int, Object?)> server;

  Map<String, dynamic> account() => {
        'id': 'me',
        'username': 'tester',
        'email': 'tester@example.test',
        'emailVerified': true,
        'publicKeys': accountKeys.map((k) => k.publicKey).toList(),
      };

  Future<void> openApp(WidgetTester tester, {Map<String, Object> saved = const {}}) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues(saved);
    phone = FakeSecureStorage();
    storage = KeyStorage.forTesting();
    auth = AuthController(storage: storage, socket: QcSocket());
    await http.runWithClient(
      auth.bootstrap,
      () => MockClient((request) async {
        final (status, body) = server['${request.method} ${request.url.path}'] ?? (404, {'error': 'Not found'});
        return http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});
      }),
    );
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => ThemeController(storage)),
        ChangeNotifierProvider.value(value: auth),
      ],
      child: const QuantumChatApp(),
    ));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
  }

  Future<void> submitLogin(WidgetTester tester) async {
    await tester.tap(find.text('Sign in'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'name@example.com'), 'tester@example.test');
    await tester.enterText(find.widgetWithText(TextField, 'Your password'), 'a-password');
    await tester.tap(find.text('Log in'));
    await tester.pumpAndSettle();
  }

  setUp(() {
    accountKeys = generateKeySet();
    server = {
      'POST /api/auth/login': (
        200,
        {
          'success': true,
          'data': {'token': 't1', 'sessionId': 's1', 'user': account()},
        }
      ),
    };
  });

  testWidgets('the login page closes after a successful login', (tester) async {
    await openApp(tester);
    await submitLogin(tester);
    expect(find.byType(LoginScreen), findsNothing);
    expect(find.byType(UnlockKeysScreen), findsOneWidget);
    expect(find.textContaining("doesn't have the keys for tester"), findsOneWidget);
    expect(storage.getRememberedEmail(), 'tester@example.test');
  });

  testWidgets('it also closes after a two-factor code', (tester) async {
    server['POST /api/auth/2fa/verify'] = server['POST /api/auth/login']!;
    server['POST /api/auth/login'] = (
      200,
      {
        'success': true,
        'data': {'requires2fa': true, 'tempToken': 'temp'},
      }
    );
    await openApp(tester);
    await submitLogin(tester);
    await tester.enterText(find.byType(TextField), '123456');
    await tester.tap(find.text('Verify & continue'));
    await tester.pumpAndSettle();
    expect(find.byType(LoginScreen), findsNothing);
    expect(find.byType(UnlockKeysScreen), findsOneWidget);
  });

  testWidgets('a wrong password keeps the page open and says so', (tester) async {
    server['POST /api/auth/login'] = (401, {'success': false, 'error': 'Invalid email or password'});
    await openApp(tester);
    await submitLogin(tester);
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.text('Incorrect email or password.'), findsOneWidget);
  });

  testWidgets('keys already on the phone but replaced elsewhere are explained', (tester) async {
    await openApp(tester);
    await storage.addKeySetToRing('me', generateKeySet());
    await submitLogin(tester);
    expect(find.textContaining('has older keys for tester'), findsOneWidget);
  });

  testWidgets('unreadable secure storage offers a retry and does not claim the keys are gone', (tester) async {
    await openApp(tester);
    await storage.addKeySetToRing('me', accountKeys);
    storage.forgetCachedKeys();
    phone.failReads = true;
    await submitLogin(tester);
    expect(find.text("Can't read your encryption keys"), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.textContaining("doesn't have the keys"), findsNothing);
    expect(phone.values, contains('qc_keyring_me'));
  });

  testWidgets('importing the right keys unlocks the account, the wrong ones are refused', (tester) async {
    await openApp(tester);
    await submitLogin(tester);
    server['GET /api/auth/me'] = (
      200,
      {
        'success': true,
        'data': {'user': account()},
      }
    );
    await expectLater(
      auth.importKeys(generateKeySet().map((k) => k.secretKey).toList()),
      throwsA(predicate((e) => '$e'.contains('belong to another account'))),
    );
    expect(auth.keyring, KeyringStatus.missing);
    expect(phone.values, isEmpty);
    // An older set in the same file doesn't get in the way of the current one.
    await auth.importKeys([...generateKeySet(), ...accountKeys].map((k) => k.secretKey).toList());
    expect(auth.keyring, KeyringStatus.ready);
  });

  testWidgets('an ended session returns to the start page and says why', (tester) async {
    server['GET /api/auth/me'] = (401, {'success': false, 'error': 'Session revoked or invalid'});
    await openApp(tester, saved: {'qc_token': 'old', 'qc_user': jsonEncode(account())});
    expect(find.byType(LandingScreen), findsOneWidget);
    expect(find.text('Your session has ended. Please sign in again.'), findsOneWidget);
    expect(storage.getToken(), isNull);
  });
}
