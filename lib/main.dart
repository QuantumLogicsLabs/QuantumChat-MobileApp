import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'api/qc_socket.dart';
import 'app.dart';
import 'crypto/key_storage.dart';
import 'state/auth_controller.dart';
import 'state/chat_controller.dart';
import 'state/live_controller.dart';
import 'state/theme_controller.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Surface unexpected errors instead of a silent black screen.
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    debugPrint('FlutterError: ${details.exceptionAsString()}');
  };
  ErrorWidget.builder = _errorView;

  final storage = KeyStorage.instance;
  final socket = QcSocket();
  final theme = ThemeController(storage);
  var themeLoaded = false;
  try {
    await storage.init().timeout(const Duration(seconds: 5));
    await theme.load();
    themeLoaded = true;
  } catch (e) {
    debugPrint('Settings not ready at launch: $e');
  }
  final auth = AuthController(storage: storage, socket: socket);

  // Show UI immediately — ChatController is lazy so landing/boot never
  // pays for inbox/socket wiring on frame 0.
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: theme),
        ChangeNotifierProvider.value(value: auth),
        ChangeNotifierProvider(
          lazy: true,
          create: (_) => ChatController(
            auth: auth,
            storage: storage,
            socket: socket,
          ),
        ),
        ChangeNotifierProvider(
          lazy: true,
          create: (_) => LiveController(auth: auth, storage: storage, socket: socket),
        ),
      ],
      child: const QuantumChatApp(),
    ),
  );

  // Fire-and-forget so secure-storage / network cannot stall the UI isolate.
  unawaited(auth.bootstrap().then((_) {
    if (!themeLoaded && auth.ready) unawaited(theme.load());
  }));
}

/// Never show a silent black failure — surface the error brightly.
Widget _errorView(FlutterErrorDetails details) {
  return Material(
    color: const Color(0xFF1A0A0A),
    child: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: ListView(
          children: [
            const Text(
              'QuantumChat hit an error',
              style: TextStyle(color: Color(0xFFFF6B6B), fontSize: 20, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 12),
            Text(
              details.exceptionAsString(),
              style: const TextStyle(color: Colors.white70, fontSize: 13),
            ),
          ],
        ),
      ),
    ),
  );
}
