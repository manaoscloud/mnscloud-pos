import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pointycastle/export.dart';
import 'package:mnscloud_pos/src/core/canonical_json.dart';
import 'package:mnscloud_pos/src/offline/background_sync_io.dart';
import 'package:mnscloud_pos/src/offline/p256.dart';
import 'package:mnscloud_pos/src/offline/sqlite_store.dart';
import 'package:mnscloud_pos/src/offline/sync_engine.dart';
import 'package:mnscloud_pos/src/security/seller_pin.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SqliteOfflineStore store;
  setUp(() {
    store = SqliteOfflineStore.open(':memory:');
  });
  tearDown(() => store.close());
  void grant() {
    final salt = Uint8List.fromList(List.generate(16, (i) => i));
    final derive = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))..init(Pbkdf2Parameters(salt, 210000, 32));
    String hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    store.setMeta(
      'grant',
      jsonEncode({
        'SogUUID': 'g',
        'SogStatus': 'active',
        'SogValidUntil': DateTime.now().add(const Duration(days: 1)).toUtc().toIso8601String(),
        'SogSellers': ['seller'],
      }),
    );
    store.setMeta(
      'sellers',
      jsonEncode([
        {
          'SaleSellerUUID': 'seller',
          'Code': '101',
          'Name': 'Ana',
          'Profile': 'cashier',
          'PinOfflineIterations': 210000,
          'PinOfflineSalt': hex(salt),
          'PinOfflineVerifier': hex(derive.process(Uint8List.fromList(utf8.encode('234567')))),
        },
      ]),
    );
  }

  test('server PBKDF2 verifier, profile, lockout and revoked grant fail closed', () {
    grant();
    final pin = SellerPin(store);
    expect(pin.verify('101', '234567')['Name'], 'Ana');
    expect(() => pin.verify('101', '234567', supervisor: true), throwsStateError);
    for (var i = 0; i < 5; i++) {
      expect(() => pin.verify('101', '999999'), throwsStateError);
    }
    expect(() => pin.verify('101', '234567'), throwsStateError);
    store.setMeta('seller.lock.seller', null);
    store.setMeta('grant', null);
    expect(() => pin.verify('101', '234567'), throwsStateError);
  });
  test('background pushes with device alone after seller signout, preserving scope and signature', () async {
    final key = P256Key.generate();
    store.setMeta('device', jsonEncode({'SdvUUID': 'device', 'CommerceAccountUUID': 'shop'}));
    store.setMeta('device_environment', 'tenant');
    store.setMeta('session.api', 'https://pos.test/api/v1');
    store.openSession({
      'sessionUUID': 'cash',
      'terminalUUID': 'terminal',
      'openedAt': 'now',
      'openingAmount': '0',
    }, SyncEngine.entry({'operationUUID': 'op', 'kind': 'pos.cash.open', 'sellerUUID': 'seller', 'payload': {}}));
    final requests = <http.Request>[];
    final client = MockClient((r) async {
      requests.add(r);
      expect(r.headers['authorization'], isNull);
      expect(r.headers['x-environment-uuid'], 'tenant');
      expect(r.headers['x-commerce-account-uuid'], 'shop');
      expect(r.headers['x-device-signature'], isNotEmpty);
      if (r.url.path.endsWith('/push')) {
        expect(jsonDecode(r.body)['operations'][0]['operation']['sellerUUID'], 'seller');
        return http.Response(
          jsonEncode({
            'data': {
              'results': [
                {'operationUUID': 'op', 'status': 'ACCEPTED'},
              ],
            },
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'data': {'items': [], 'cursor': 'c', 'done': true, 'checksum': payloadHash([]), 'grant': null, 'sellers': []},
        }),
        200,
      );
    });
    expect(await backgroundSyncOnce(store, key, httpClient: client), isNull);
    expect(requests.first.url.path, '/api/v1/pos/sync/push');
    expect(store.operationStatus('op'), 'done');
    expect(store.meta('grant'), isNull);
    expect(store.meta('sellers'), '[]');
  });
}
