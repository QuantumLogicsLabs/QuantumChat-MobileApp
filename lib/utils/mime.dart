import 'package:mime/mime.dart';

/// The real type of a file, judged by its first bytes and then its extension.
String mimeTypeFor(String filename, {List<int>? bytes}) {
  final header = bytes == null || bytes.length <= 16 ? bytes : bytes.sublist(0, 16);
  return lookupMimeType(filename, headerBytes: header) ?? 'application/octet-stream';
}
