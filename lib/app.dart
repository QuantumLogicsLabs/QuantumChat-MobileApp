import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'crypto/key_storage.dart';
import 'screens/chat_home_screen.dart';
import 'screens/landing_screen.dart';
import 'screens/unlock_keys_screen.dart';
import 'state/auth_controller.dart';
import 'state/theme_controller.dart';
import 'theme/qc_theme.dart';

class QuantumChatApp extends StatelessWidget {
  const QuantumChatApp({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeController>();
    return MaterialApp(
      title: 'QuantumChat',
      debugShowCheckedModeBanner: false,
      theme: QcTheme.material(theme.colors),
      // Never show a silent black failure — surface the error brightly.
      builder: (context, child) {
        ErrorWidget.builder = (details) {
          return Material(
            color: const Color(0xFF1A0A0A),
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: ListView(
                  children: [
                    const Text(
                      'QuantumChat hit an error',
                      style: TextStyle(
                        color: Color(0xFFFF6B6B),
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                      ),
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
        };
        return child ?? const SizedBox.shrink();
      },
      home: const _RootGate(),
    );
  }
}

class _RootGate extends StatefulWidget {
  const _RootGate();

  @override
  State<_RootGate> createState() => _RootGateState();
}

class _RootGateState extends State<_RootGate> {
  /// Hold a simple boot frame so the engine always paints something visible
  /// before we mount ChatHome / Landing (those trees are heavy on emulators).
  bool _allowHeavy = false;

  late final AuthController _auth = context.read<AuthController>();
  late final AppLifecycleListener _lifecycle;
  String? _accountId;

  @override
  void initState() {
    super.initState();
    _accountId = _auth.user?.id;
    _auth.addListener(_closeScreensOfOldAccount);
    _lifecycle = AppLifecycleListener(onResume: _refreshUnverifiedAccount);
    // Give the engine two frames + a short delay so software/Skia can present
    // before we mount landing or chat (avoids logo → black on slow AVDs).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future<void>.delayed(const Duration(milliseconds: 250), () {
        if (!mounted) return;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() => _allowHeavy = true);
        });
      });
    });
  }

  @override
  void dispose() {
    _auth.removeListener(_closeScreensOfOldAccount);
    _lifecycle.dispose();
    super.dispose();
  }

  /// Screens stacked above this one belong to the account that was signed in
  /// when they were opened, so they close when it signs out.
  void _closeScreensOfOldAccount() {
    final id = _auth.user?.id;
    if (_accountId != null && id != _accountId) {
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
    _accountId = id;
  }

  /// The email address may have been verified in a browser in the meantime.
  Future<void> _refreshUnverifiedAccount() async {
    if (_auth.user?.emailVerified != false) return;
    try {
      await _auth.refreshUser();
    } catch (e) {
      debugPrint('refresh on resume failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthController>();

    if (auth.startupError != null) {
      return _BootScreen(message: auth.startupError!, onRetry: auth.bootstrap);
    }
    if (!auth.ready || !_allowHeavy) return const _BootScreen(message: 'Starting…');
    if (auth.user == null) return const LandingScreen();
    return switch (auth.keyring) {
      KeyringStatus.ready => const ChatHomeScreen(),
      KeyringStatus.unknown => const _BootScreen(message: 'Checking your encryption keys…'),
      _ => const UnlockKeysScreen(),
    };
  }
}

class _BootScreen extends StatelessWidget {
  const _BootScreen({required this.message, this.onRetry});

  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF1A1214),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text.rich(
                TextSpan(
                  text: 'Quantum',
                  style: TextStyle(color: Color(0xFFF6E6D8), fontSize: 28, fontWeight: FontWeight.w800),
                  children: [
                    TextSpan(text: 'Chat', style: TextStyle(color: Color(0xFFE8B9AE))),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              if (onRetry == null) const CircularProgressIndicator(color: Color(0xFFE8B9AE)),
              const SizedBox(height: 16),
              Text(
                message,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Color(0xFFB39A95), fontSize: 13),
              ),
              if (onRetry != null) TextButton(onPressed: onRetry, child: const Text('Try again')),
            ],
          ),
        ),
      ),
    );
  }
}
