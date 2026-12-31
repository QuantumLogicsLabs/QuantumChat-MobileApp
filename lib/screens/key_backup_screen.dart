import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../crypto/key_storage.dart';
import '../state/auth_controller.dart';
import '../state/theme_controller.dart';
import '../utils/key_file.dart';
import '../widgets/common.dart';
import '../widgets/passphrase_dialog.dart';

/// Lets the user keep a copy of their encryption keys. Shown after signing up
/// or creating new keys, and from Settings.
class KeyBackupScreen extends StatefulWidget {
  const KeyBackupScreen({super.key, this.justCreated = false});

  /// The keys are brand new, so nothing else holds a copy of them yet.
  final bool justCreated;

  @override
  State<KeyBackupScreen> createState() => _KeyBackupScreenState();
}

class _KeyBackupScreenState extends State<KeyBackupScreen> {
  bool _backedUp = false;
  bool _saved = false;
  String? _error;

  Future<void> _backUp() async {
    final auth = context.read<AuthController>();
    final done = await showPassphraseDialog(
      context,
      title: 'Choose a passphrase',
      message: "You'll need it to restore your keys. It can't be reset, so write it down.",
      actionLabel: 'Back up',
      choosingNew: true,
      onSubmit: auth.backUpToVault,
    );
    if (done && mounted) setState(() => _backedUp = true);
  }

  Future<void> _saveFile() async {
    final auth = context.read<AuthController>();
    final user = auth.user;
    if (user == null) return;
    String? failure;
    var saved = false;
    try {
      saved = await saveKeyFile(user: user, secretKeys: await auth.currentSecretKeys());
    } on KeyringUnavailableException catch (e) {
      failure = '$e';
    } catch (e) {
      debugPrint('saving keys.txt failed: $e');
      failure = "The file couldn't be saved there. Choose another place and try again.";
    }
    if (!mounted) return;
    setState(() {
      _saved = _saved || saved;
      _error = failure;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.watch<ThemeController>().colors;
    final safe = _backedUp || _saved;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Encryption keys'),
        automaticallyImplyLeading: !widget.justCreated,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            Icon(Icons.key_outlined, color: colors.accent, size: 44),
            const SizedBox(height: 16),
            Text(
              'Keep a copy of your keys',
              textAlign: TextAlign.center,
              style: TextStyle(color: colors.textPrimary, fontSize: 22, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 10),
            Text(
              "Without these keys nobody can read your messages, and QuantumChat can't recover them for you. "
              'You need them to sign in on another phone or on the website.',
              textAlign: TextAlign.center,
              style: TextStyle(color: colors.textSecondary, height: 1.45),
            ),
            const SizedBox(height: 24),
            _BackupOption(
              icon: Icons.cloud_done_outlined,
              title: 'Back up with a passphrase',
              detail: _backedUp
                  ? 'Done. Restore it on any device with your passphrase.'
                  : 'Encrypted on this phone before it reaches the server. Easiest to restore.',
              done: _backedUp,
              onTap: _backUp,
            ),
            const SizedBox(height: 12),
            _BackupOption(
              icon: Icons.description_outlined,
              title: 'Save keys.txt',
              detail: _saved
                  ? 'Saved. Keep the file private.'
                  : 'Anyone who has this file can read your messages, so keep it private.',
              done: _saved,
              onTap: _saveFile,
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: colors.error)),
            ],
            if (widget.justCreated) ...[
              const SizedBox(height: 28),
              if (safe)
                QcPrimaryButton(
                  label: 'Continue to chat',
                  onPressed: () => Navigator.of(context).popUntil((r) => r.isFirst),
                )
              else
                TextButton(
                  onPressed: () => Navigator.of(context).popUntil((r) => r.isFirst),
                  child: Text('Skip for now', style: TextStyle(color: colors.textMuted)),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class _BackupOption extends StatelessWidget {
  const _BackupOption({
    required this.icon,
    required this.title,
    required this.detail,
    required this.done,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String detail;
  final bool done;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.watch<ThemeController>().colors;
    return Material(
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: done ? colors.success : colors.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        onTap: onTap,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        leading: Icon(done ? Icons.check_circle : icon, color: done ? colors.success : colors.accent),
        title: Text(title, style: TextStyle(color: colors.textPrimary, fontWeight: FontWeight.w700)),
        subtitle: Text(detail, style: TextStyle(color: colors.textSecondary, height: 1.35)),
      ),
    );
  }
}
