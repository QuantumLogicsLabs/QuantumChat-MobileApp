import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../crypto/key_storage.dart';
import '../crypto/key_vault.dart';
import '../models/models.dart';
import '../state/theme_controller.dart';

/// Asks for a key backup passphrase and runs [onSubmit] with it. Errors show in
/// the dialog, which closes with `true` once [onSubmit] succeeds.
Future<bool> showPassphraseDialog(
  BuildContext context, {
  required String title,
  required String message,
  required String actionLabel,
  required Future<void> Function(String passphrase) onSubmit,
  bool choosingNew = false,
}) async {
  final done = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _PassphraseDialog(
      title: title,
      message: message,
      actionLabel: actionLabel,
      onSubmit: onSubmit,
      choosingNew: choosingNew,
    ),
  );
  return done ?? false;
}

class _PassphraseDialog extends StatefulWidget {
  const _PassphraseDialog({
    required this.title,
    required this.message,
    required this.actionLabel,
    required this.onSubmit,
    required this.choosingNew,
  });

  final String title;
  final String message;
  final String actionLabel;
  final Future<void> Function(String passphrase) onSubmit;

  /// Checks the length and asks for the passphrase twice.
  final bool choosingNew;

  @override
  State<_PassphraseDialog> createState() => _PassphraseDialogState();
}

class _PassphraseDialogState extends State<_PassphraseDialog> {
  final _passphrase = TextEditingController();
  final _repeat = TextEditingController();
  bool _visible = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _passphrase.dispose();
    _repeat.dispose();
    super.dispose();
  }

  String? _check() {
    if (_passphrase.text.isEmpty) return 'Enter the passphrase.';
    if (!widget.choosingNew) return null;
    if (_passphrase.text.length < minVaultPassphraseLength) {
      return 'Use at least $minVaultPassphraseLength characters.';
    }
    if (_passphrase.text != _repeat.text) return "The two passphrases don't match.";
    return null;
  }

  Future<void> _submit() async {
    if (_busy) return;
    final problem = _check();
    setState(() {
      _error = problem;
      _busy = problem == null;
    });
    if (problem != null) return;
    String? failure;
    try {
      await widget.onSubmit(_passphrase.text);
    } on ApiException catch (e) {
      failure = e.message;
    } on KeyringUnavailableException catch (e) {
      failure = '$e';
    } catch (e, st) {
      debugPrint('passphrase action failed: $e\n$st');
      failure = 'Something went wrong. Please try again.';
    }
    if (!mounted) return;
    if (failure == null) {
      Navigator.pop(context, true);
      return;
    }
    setState(() {
      _busy = false;
      _error = failure;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.watch<ThemeController>().colors;
    return AlertDialog(
      backgroundColor: colors.surface,
      scrollable: true,
      title: Text(widget.title, style: TextStyle(color: colors.textPrimary)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.message, style: TextStyle(color: colors.textSecondary, height: 1.4)),
          const SizedBox(height: 16),
          TextField(
            controller: _passphrase,
            autofocus: true,
            enabled: !_busy,
            obscureText: !_visible,
            autocorrect: false,
            enableSuggestions: false,
            textInputAction: widget.choosingNew ? TextInputAction.next : TextInputAction.done,
            onSubmitted: widget.choosingNew ? null : (_) => _submit(),
            decoration: InputDecoration(
              hintText: 'Passphrase',
              suffixIcon: IconButton(
                onPressed: () => setState(() => _visible = !_visible),
                tooltip: _visible ? 'Hide passphrase' : 'Show passphrase',
                icon: Icon(_visible ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 20),
              ),
            ),
          ),
          if (widget.choosingNew) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _repeat,
              enabled: !_busy,
              obscureText: !_visible,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
              decoration: const InputDecoration(hintText: 'Repeat passphrase'),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: TextStyle(color: colors.error)),
          ],
        ],
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context, false), child: const Text('Cancel')),
        TextButton(
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(widget.actionLabel),
        ),
      ],
    );
  }
}
