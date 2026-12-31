import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../crypto/key_storage.dart';
import '../models/models.dart';
import '../state/auth_controller.dart';
import '../state/theme_controller.dart';
import '../utils/key_file.dart';
import '../widgets/common.dart';
import '../widgets/passphrase_dialog.dart';
import 'key_backup_screen.dart';

enum _Backup { checking, found, none, unknown }

/// Shown when the user is signed in but this phone can't decrypt their messages.
class UnlockKeysScreen extends StatefulWidget {
  const UnlockKeysScreen({super.key});

  @override
  State<UnlockKeysScreen> createState() => _UnlockKeysScreenState();
}

class _UnlockKeysScreenState extends State<UnlockKeysScreen> {
  _Backup _backup = _Backup.checking;
  DateTime? _backupDate;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _lookForBackup();
  }

  Future<void> _lookForBackup() async {
    var result = _Backup.unknown;
    try {
      final record = await context.read<AuthController>().api.getKeyVault();
      result = record == null ? _Backup.none : _Backup.found;
      _backupDate = record?.updatedAt;
    } on ApiException catch (e) {
      debugPrint('backup check failed: ${e.message}');
    }
    if (mounted) setState(() => _backup = result);
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    String? failure;
    try {
      await action();
    } on ApiException catch (e) {
      failure = e.message;
    } on KeyringUnavailableException catch (e) {
      failure = '$e';
    } catch (e, st) {
      debugPrint('unlock action failed: $e\n$st');
      failure = 'Something went wrong. Please try again.';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = failure;
    });
  }

  Future<void> _restore() {
    return showPassphraseDialog(
      context,
      title: 'Restore from backup',
      message: 'Enter the passphrase you chose when you made the backup. It is not your account password.',
      actionLabel: 'Restore',
      onSubmit: context.read<AuthController>().restoreFromVault,
    );
  }

  Future<void> _import() {
    final auth = context.read<AuthController>();
    return _run(() async {
      final keys = await pickKeyFile();
      if (keys != null) await auth.importKeys(keys);
    });
  }

  Future<bool> _confirm({required String title, required String message, required String action}) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final colors = ctx.watch<ThemeController>().colors;
        return AlertDialog(
          backgroundColor: colors.surface,
          title: Text(title, style: TextStyle(color: colors.textPrimary)),
          content: Text(message, style: TextStyle(color: colors.textSecondary, height: 1.4)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(action, style: TextStyle(color: colors.error)),
            ),
          ],
        );
      },
    );
    return confirmed == true && mounted;
  }

  Future<void> _createNewKeys() async {
    final auth = context.read<AuthController>();
    final navigator = Navigator.of(context);
    final confirmed = await _confirm(
      title: 'Create new keys?',
      message: "You can chat again straight away, but this phone won't be able to read messages sent before now. "
          'Your other devices, including the website, will ask for the new keys too.',
      action: 'Create new keys',
    );
    if (!confirmed) return;
    await _run(() async {
      await auth.regenerateKeys();
      await navigator.push(MaterialPageRoute<void>(builder: (_) => const KeyBackupScreen(justCreated: true)));
    });
  }

  Future<void> _eraseUnreadableKeys() async {
    final auth = context.read<AuthController>();
    final confirmed = await _confirm(
      title: 'Erase the saved keys?',
      message: 'This deletes the keys of every account used on this phone. Only do it if trying again and restarting '
          'the phone did not help, and you have a backup or keys.txt.',
      action: 'Erase keys',
    );
    if (!confirmed) return;
    await _run(() async {
      await auth.storage.eraseAllKeys();
      await auth.refreshKeyring();
    });
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthController>();
    final colors = context.watch<ThemeController>().colors;
    final unreadable = auth.keyring == KeyringStatus.unavailable;
    final name = auth.user?.username ?? 'this account';

    final String explanation;
    if (unreadable) {
      explanation = "This phone's secure storage isn't responding. Your keys have not been changed.";
    } else if (auth.keyring == KeyringStatus.outdated) {
      explanation = 'This phone has older keys for $name. They were replaced on another device, '
          'so it needs the current ones to read your messages.';
    } else {
      explanation = 'Your messages can only be read with keys that stay on your own devices. '
          "This phone doesn't have the keys for $name yet.";
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('QuantumChat'),
        actions: [
          IconButton(
            onPressed: _busy ? null : () => auth.logout(),
            icon: Icon(Icons.logout, color: colors.textSecondary),
            tooltip: 'Log out',
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Column(
                children: [
                  Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                      color: colors.accentMuted,
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Icon(Icons.lock_outline, color: colors.accent, size: 32),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    unreadable ? "Can't read your encryption keys" : 'Unlock your encryption keys',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: colors.textPrimary, fontSize: 22, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    explanation,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: colors.textSecondary, height: 1.45),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(_error!, style: TextStyle(color: colors.error), textAlign: TextAlign.center),
                  ],
                  const SizedBox(height: 24),
                  if (unreadable) ...[
                    QcPrimaryButton(label: 'Try again', loading: _busy, onPressed: () => _run(auth.refreshKeyring)),
                    const SizedBox(height: 10),
                    TextButton(
                      onPressed: _busy ? null : _eraseUnreadableKeys,
                      child: Text('Erase saved keys', style: TextStyle(color: colors.error)),
                    ),
                  ] else
                    ..._unlockOptions(colors.textPrimary, colors.textSecondary, colors.textMuted),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _unlockOptions(Color primary, Color secondary, Color muted) {
    final date = _backupDate;
    return [
      switch (_backup) {
        _Backup.checking => const Padding(
            padding: EdgeInsets.all(12),
            child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
          ),
        _Backup.none => Column(
            children: [
              Text(
                "Do you use QuantumChat on the website? Open Settings there, then Security, and choose “Backup to vault”. "
                'After that, check again here.',
                textAlign: TextAlign.center,
                style: TextStyle(color: primary, height: 1.45),
              ),
              const SizedBox(height: 14),
              QcPrimaryButton(
                label: 'Check for a backup',
                loading: _busy,
                onPressed: () {
                  setState(() => _backup = _Backup.checking);
                  _lookForBackup();
                },
              ),
            ],
          ),
        _Backup.found || _Backup.unknown => Column(
            children: [
              QcPrimaryButton(label: 'Restore from backup', loading: _busy, onPressed: _restore),
              if (date != null) ...[
                const SizedBox(height: 8),
                Text(
                  'Backed up on ${DateFormat.yMMMd().format(date.toLocal())}',
                  style: TextStyle(color: muted, fontSize: 12),
                ),
              ],
            ],
          ),
      },
      const SizedBox(height: 12),
      SizedBox(
        width: double.infinity,
        height: 48,
        child: OutlinedButton(onPressed: _busy ? null : _import, child: const Text('Import keys.txt')),
      ),
      const SizedBox(height: 10),
      TextButton(
        onPressed: _busy ? null : _createNewKeys,
        child: Text('Lost your keys? Create new ones', style: TextStyle(color: secondary)),
      ),
    ];
  }
}
