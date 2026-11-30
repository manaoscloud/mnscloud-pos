import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import '../offline/device_runtime.dart';
import '../offline/store.dart';
import '../core/ids.dart';

/// Server-issued verifiers only; never create an independent local seller PIN.
class SellerPin {
  SellerPin(this.store);
  static const maxLength = 6;
  static bool valid(String pin) => RegExp(r'^[0-9]{6}$').hasMatch(pin);
  final OfflineStore store;
  List<Map<String, dynamic>> get sellers => [
    for (final row in jsonDecode(store.meta('sellers') ?? '[]') as List) (row as Map).cast<String, dynamic>(),
  ];
  Map<String, dynamic> verify(String code, String pin, {bool supervisor = false}) {
    final raw = store.meta('grant');
    final grant = raw == null ? null : OfflineGrant((jsonDecode(raw) as Map).cast<String, dynamic>());
    if (grant == null || !grant.validAt(DateTime.now().toUtc())) {
      throw StateError('Autorização offline indisponível.');
    }
    final seller = sellers.where((s) => s['Code']?.toString() == code).firstOrNull;
    if (seller == null || !grant.sellers.contains(normalizeUuid(seller['SaleSellerUUID'].toString()))) {
      throw StateError('Vendedor não autorizado neste dispositivo.');
    }
    final id = seller['SaleSellerUUID'].toString();
    final until = DateTime.tryParse(store.meta('seller.lock.$id') ?? '');
    if (until != null && DateTime.now().isBefore(until)) {
      throw StateError('PIN bloqueado por 15 minutos.');
    }
    final rounds = int.tryParse(seller['PinOfflineIterations'].toString());
    if (rounds != 210000) throw StateError('Verificador offline inválido.');
    Uint8List hex(String text) =>
        Uint8List.fromList([for (var i = 0; i < text.length; i += 2) int.parse(text.substring(i, i + 2), radix: 16)]);
    final salt = hex(seller['PinOfflineSalt'].toString());
    final expected = hex(seller['PinOfflineVerifier'].toString());
    if (salt.length != 16 || expected.length != 32) {
      throw StateError('Verificador offline inválido.');
    }
    final derive = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))..init(Pbkdf2Parameters(salt, rounds!, 32));
    final actual = derive.process(Uint8List.fromList(utf8.encode(pin)));
    var difference = 0;
    for (var i = 0; i < 32; i++) {
      difference |= actual[i] ^ expected[i];
    }
    if (difference != 0) {
      final failures = (int.tryParse(store.meta('seller.fail.$id') ?? '') ?? 0) + 1;
      store.setMeta('seller.fail.$id', '$failures');
      if (failures >= 5) {
        store.setMeta('seller.lock.$id', DateTime.now().add(const Duration(minutes: 15)).toIso8601String());
        store.setMeta('seller.fail.$id', null);
      }
      throw StateError('Código ou PIN inválido.');
    }
    store.setMeta('seller.fail.$id', null);
    if (supervisor && seller['Profile'] != 'supervisor') {
      throw StateError('Supervisor necessário.');
    }
    return seller;
  }
}
