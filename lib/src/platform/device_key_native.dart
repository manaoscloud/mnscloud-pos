import 'dart:convert';

import '../offline/device_host.dart';
import '../offline/p256.dart';
import '../offline/session_vault.dart';
import '../api/api_client.dart';

class DeviceKey {
  DeviceKey(this.host);
  final DeviceHost? host;
  P256Key? _key;
  Map<String, dynamic>? row;
  Future<dynamic> exclusive(Future<dynamic> Function() work) async {
    try {
      return await SessionVault(host!.store).foreground(work);
    } on StateError catch (e) {
      if (e.message != 'Background sync is running.') rethrow;
      throw ApiException(ApiFailureKind.unreachable, e.message);
    }
  }

  Future<void> load() async {
    final h = host;
    if (h == null) throw StateError('Secure device storage is unavailable.');
    _key = await h.loadKey();
    final raw = h.store.meta('activation');
    if (raw != null) row = (jsonDecode(raw) as Map).cast<String, dynamic>();
  }

  Future<void> generate() async {
    if (_key != null) return;
    _key = P256Key.generate();
    await host!.saveKey(_key!);
  }

  Future<String> publicKey() async => _key!.spkiBase64;
  Future<String> sign(String message) async => _key!.sign(message);
  Future<int> nextCounter() async => host!.store.nextCounter();
  Future<void> saveRow(Map<String, dynamic> value) async {
    value = {
      for (final field in ['DeviceUUID', 'TerminalUUID', 'TenantUUID', 'CommerceAccountUUID', 'TerminalName'])
        field: value[field],
    };
    if (value.values.any((v) => v is! String || v.isEmpty)) {
      throw StateError('Invalid activation identity.');
    }
    host!.store.setMeta('activation', jsonEncode(value));
    host!.store.setMeta('device_environment', value['TenantUUID'].toString());
    host!.store.setMeta(
      'device',
      jsonEncode({...value, 'SdvUUID': value['DeviceUUID'], 'PosTerminalPtmUUID': value['TerminalUUID']}),
    );
    row = value;
  }
}
