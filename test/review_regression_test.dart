import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mnscloud_pos/src/api/api_client.dart';
import 'package:mnscloud_pos/src/api/pos_api.dart';
import 'package:mnscloud_pos/src/core/models.dart';
import 'package:mnscloud_pos/src/core/money.dart';
import 'package:mnscloud_pos/src/offline/device_host.dart';
import 'package:mnscloud_pos/src/offline/device_runtime.dart';
import 'package:mnscloud_pos/src/offline/session_vault.dart';
import 'package:mnscloud_pos/src/offline/sqlite_store.dart';
import 'package:mnscloud_pos/src/offline/sync_engine.dart';
import 'package:mnscloud_pos/src/platform/device_key_native.dart';
import 'package:mnscloud_pos/src/state/pos_controller.dart';

import 'device_runtime_test.dart' show NoServer;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SqliteOfflineStore store;
  setUp(() => store = SqliteOfflineStore.open(':memory:'));
  tearDown(() => store.close());
  DeviceRuntime runtime() =>
      DeviceRuntime(store: store, engine: SyncEngine(store, NoServer()), deviceUuid: 'd', terminalUuid: 't');

  test('native online cancellation obtains sale-specific server override and clears on failure', () async {
    final calls = <String>[];
    final client = ApiClient(
      baseUrl: 'https://pos.test/api/v1',
      client: MockClient((r) async {
        calls.add(r.url.path);
        if (r.url.path.endsWith('/supervisor')) {
          expect(jsonDecode(r.body), {'sellerCode': 'boss', 'pin': '234567', 'action': 'cancel', 'reference': 'sale'});
          return http.Response('{"data":{"overrideToken":"once"}}', 200);
        }
        expect(r.headers['x-pos-override'], 'once');
        return http.Response('{"error":"rejected"}', 422);
      }),
    );
    final c = PosController(PosApi(client), host: DeviceHost.over(store));
    addTearDown(c.dispose);
    c.user = SignedInUser(uuid: 'seller', name: 'Seller', email: '');
    c.device = runtime();
    c.supervisorPrompt = (_) async => (code: 'boss', pin: '234567');
    expect(await c.cancelSale('sale', 'reason'), isNull);
    expect(calls.length, 2);
    expect(c.device!.overrideSellerUuid, isNull);
    c.supervisorPrompt = (_) async => null;
    expect(await c.cancelSale('sale', 'reason'), isNull);
    expect(calls.length, 2);
  });

  for (final action in ['movement', 'close', 'discount']) {
    test('online $action sends server override and requests new approval after failure', () async {
      var approvals = 0;
      var writes = 0;
      final client = ApiClient(
        baseUrl: 'https://pos.test/api/v1',
        client: MockClient((r) async {
          if (r.url.path.endsWith('/supervisor')) {
            approvals++;
            expect(jsonDecode(r.body)['action'], action);
            return http.Response('{"data":{"overrideToken":"once"}}', 200);
          }
          writes++;
          expect(r.headers['x-pos-override'], 'once');
          return http.Response('{"error":"rejected"}', 422);
        }),
      );
      final c = PosController(PosApi(client));
      addTearDown(c.dispose);
      c.user = SignedInUser(uuid: 'seller', name: 'Seller', email: '');
      c.terminal = PosTerminal.fromJson({'PtmUUID': 't'});
      c.session = CashSession.fromJson({'PcsUUID': 'cash', 'PcsStatus': 'open'});
      c.supervisorPrompt = (_) async => (code: 'boss', pin: '234567');
      c.cart.add(
        CartLine(
          item: CatalogItem(uuid: 'p', name: 'P', price: Decimal.parse('10'), priceSource: 'base'),
          quantity: Decimal.parse('1'),
        )..discount = Decimal.parse('1'),
      );
      c.payments.add(PaymentEntry(method: PaymentMethod.cash, amount: Decimal.parse('9')));
      Future<void> invoke() async {
        if (action == 'movement') await c.cashMovement('supply', Decimal.parse('1'), null);
        if (action == 'close') await c.closeSession(Decimal.zero(), null);
        if (action == 'discount') await c.finish();
      }

      await invoke();
      c.supervisorPrompt = (_) async => null;
      await invoke();
      expect(approvals, 1);
      expect(writes, 1);
    });
  }

  test('invalid attribution writes neither sale, cash nor outbox for either alias', () {
    final d = runtime();
    store.setMeta(
      'grant',
      jsonEncode({
        'SogUUID': 'g',
        'SogStatus': 'active',
        'SogValidUntil': DateTime.now().add(const Duration(days: 1)).toIso8601String(),
        'SogSellers': ['cashier', 'removed'],
        'SogMaxSaleValue': '100',
      }),
    );
    store.setMeta(
      'sellers',
      jsonEncode([
        {'SaleSellerUUID': 'cashier', 'Profile': 'cashier'},
      ]),
    );
    final cash = d.openSession('cashier', Decimal.zero());
    for (final field in ['sellerUUID', 'saleSellerUUID']) {
      for (final id in ['foreign', 'removed']) {
        expect(
          () => d.recordSale(
            'cashier',
            {'saleUUID': 'sale', 'occurredAt': DateTime.now().toIso8601String(), 'sessionUUID': cash.uuid, field: id},
            Decimal.parse('1'),
            Decimal.parse('1'),
            [],
          ),
          throwsA(isA<OfflineLimitException>()),
        );
        expect(d.pendingOperations, 1);
        expect(store.localExpectedCash(cash.uuid), '0.0000');
        expect(d.lastSaleOperationUuid, isNull);
      }
    }
    final sale = d.recordSale(
      'cashier',
      {
        'saleUUID': 'sale',
        'occurredAt': DateTime.now().toIso8601String(),
        'sessionUUID': cash.uuid,
        'sellerUUID': 'cashier',
      },
      Decimal.parse('1'),
      Decimal.parse('1'),
      [],
    );
    expect(sale['sellerUUID'], 'cashier');
    expect(d.pendingOperations, 2);
  });

  test('foreground mutex serializes instances, retains nested lease and releases after errors', () async {
    final host = DeviceHost.over(store);
    final a = DeviceKey(host), b = DeviceKey(host);
    final entered = Completer<void>(), release = Completer<void>();
    final order = <String>[];
    final first = a.exclusive(() async {
      order.add('a');
      final lease = store.meta('sync.lease');
      await b.exclusive(() async {
        expect(store.meta('sync.lease'), lease);
      });
      expect(store.meta('sync.lease'), lease);
      entered.complete();
      await release.future;
      order.add('a-end');
    });
    await entered.future;
    final second = b.exclusive(() async => order.add('b'));
    await Future<void>.delayed(Duration.zero);
    expect(order, ['a']);
    expect(SessionVault(store).acquire('background'), isFalse);
    release.complete();
    await Future.wait([first, second]);
    expect(order, ['a', 'a-end', 'b']);
    await expectLater(a.exclusive(() async => throw StateError('failure')), throwsStateError);
    expect(store.meta('sync.lease'), isNull);
  });

  test('sync scope excludes concurrent requests without deadlocking its nested requests', () async {
    final host = DeviceHost.over(store);
    final key = DeviceKey(host);
    final entered = Completer<void>(), proceed = Completer<void>();
    final order = <String>[];
    final client = ApiClient(
      baseUrl: 'https://pos.test/api/v1',
      client: MockClient((r) async {
        order.add(r.url.path.split('/').last);
        return http.Response('{"data":{}}', 200);
      }),
    );
    client.deviceRequestLock = key.exclusive;
    final c = PosController(PosApi(client), host: host);
    addTearDown(c.dispose);
    c.device = DeviceRuntime(
      store: store,
      engine: SyncEngine(
        store,
        _PausedSync(() async {
          entered.complete();
          await proceed.future;
          await client.get('pos/nested');
        }),
      ),
      deviceUuid: 'd',
      terminalUuid: 't',
    );
    final sync = c.syncNow();
    await entered.future;
    final request = client.get('pos/outside');
    final secondSync = c.syncNow();
    await Future<void>.delayed(Duration.zero);
    expect(order, isEmpty);
    expect(SessionVault(store).acquire('background'), isFalse);
    proceed.complete();
    await Future.wait([sync, request, secondSync]).timeout(const Duration(seconds: 3));
    expect(order.take(2), ['nested', 'outside']);
    expect(store.meta('sync.lease'), isNull);
  });

  test('foreground lease renews throughout a long cycle', () async {
    final vault = SessionVault(store);
    await vault.foreground(() async {
      final initial = store.meta('sync.lease');
      await Future<void>.delayed(const Duration(milliseconds: 180));
      expect(store.meta('sync.lease'), isNot(initial));
      expect(vault.acquire('background'), isFalse);
    }, ttl: const Duration(milliseconds: 90));
    expect(vault.acquire('background'), isTrue);
  });
}

class _PausedSync implements SyncTransport {
  _PausedSync(this.pause);
  final Future<void> Function() pause;
  bool first = true;
  @override
  Future<Map<String, dynamic>> bootstrap(String? cursor) async {
    if (first) {
      first = false;
      await pause();
    }
    throw StateError('offline');
  }

  @override
  Future<Map<String, dynamic>> changes(String cursor) => bootstrap(cursor);
  @override
  Future<Map<String, dynamic>> push(List<Map<String, dynamic>> entries) => bootstrap(null);
}
