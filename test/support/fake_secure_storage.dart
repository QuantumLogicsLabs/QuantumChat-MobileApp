import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stands in for the phone's secure storage at the plugin's own channel, so the
/// options the app really sends are visible too.
class FakeSecureStorage {
  FakeSecureStorage() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, _handle);
  }

  static const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  final Map<String, String> values = {};
  final List<MethodCall> calls = [];
  bool failReads = false;
  bool failWrites = false;

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call);
    final args = Map<String, dynamic>.from(call.arguments as Map);
    final key = args['key'] as String?;
    switch (call.method) {
      case 'read':
        if (failReads) throw PlatformException(code: 'Exception encountered', message: 'read');
        return values[key];
      case 'write':
        if (failWrites) throw PlatformException(code: 'Exception encountered', message: 'write');
        values[key!] = args['value'] as String;
        return null;
      case 'delete':
        values.remove(key);
        return null;
      case 'deleteAll':
        values.clear();
        return null;
      default:
        throw UnimplementedError(call.method);
    }
  }
}
