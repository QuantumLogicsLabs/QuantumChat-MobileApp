import 'dart:convert';

import 'package:file_picker/file_picker.dart';

import '../crypto/qc_crypto.dart';
import '../models/models.dart';

/// Lets the user choose where to save `keys.txt`. Returns false if they cancel.
/// The file goes straight to the chosen place, with no copy left in the app.
Future<bool> saveKeyFile({required QcUser user, required List<String> secretKeys}) async {
  final content = formatKeyFile(
    username: user.username,
    email: user.email ?? '',
    secretKeys: secretKeys,
  );
  final path = await FilePicker.platform.saveFile(
    dialogTitle: 'Save keys.txt',
    fileName: 'keys.txt',
    type: FileType.custom,
    allowedExtensions: const ['txt'],
    bytes: utf8.encode(content),
  );
  return path != null;
}

/// Lets the user pick a `keys.txt`. Returns null if they cancel.
Future<List<String>?> pickKeyFile() async {
  final result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: const ['txt'],
    withData: true,
  );
  final bytes = result?.files.firstOrNull?.bytes;
  if (bytes == null) return null;
  // The picker copies the file into the app's cache; don't leave keys there.
  await FilePicker.platform.clearTemporaryFiles();
  return parseKeyFile(utf8.decode(bytes, allowMalformed: true));
}
