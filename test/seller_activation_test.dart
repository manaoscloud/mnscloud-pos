import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mnscloud_pos/src/api/api_client.dart';
import 'package:mnscloud_pos/src/api/pos_api.dart';
import 'package:mnscloud_pos/src/core/models.dart';
import 'package:mnscloud_pos/src/core/money.dart';
import 'package:mnscloud_pos/src/offline/device_host.dart';
import 'package:mnscloud_pos/src/offline/sqlite_store.dart';
import 'package:mnscloud_pos/src/state/pos_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('activation persists identity, signs login, blocks operation until PIN change and keeps cash on lock', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = SqliteOfflineStore.open(':memory:');
    final host = DeviceHost.over(store);
    final paths = <String>[];
    Map? submitted;
    var refuseSellers = false;
    Completer<void>? sellerResponse;
    final client = ApiClient(
      baseUrl: 'https://pos.test/api/v1',
      client: MockClient((r) async {
        paths.add(r.url.path);
        final body = r.body.isEmpty ? {} : jsonDecode(r.body) as Map;
        dynamic data;
        if (r.url.path.endsWith('/terminal/activate')) {
          expect(body['activationCode'], 'ABCDEFGH');
          expect(body['platform'], 'linux');
          final key = await host.loadKey();
          expect(
            key!.verify('MNSCLOUD-POS-TERMINAL-ACTIVATE-V1\nABCDEFGH\n${body['timestamp']}', body['proof']),
            isTrue,
          );
          data = {
            'DeviceUUID': 'device',
            'TerminalUUID': 'terminal',
            'TenantUUID': 'tenant',
            'CommerceAccountUUID': 'shop',
            'TerminalName': 'Register',
          };
        } else {
          expect(r.headers['x-device-id'], 'device');
          expect(r.headers['x-device-signature'], isNotEmpty);
          if (r.url.path.endsWith('/seller/signin')) {
            data = {
              'accessToken': 'access',
              'refreshToken': 'refresh',
              'session': {'SaleSellerUUID': 'seller', 'Name': 'Ana', 'Profile': 'cashier', 'PinMustChange': 1},
            };
          } else if (r.url.path.endsWith('/pos/sellers')) {
            await sellerResponse?.future;
            if (refuseSellers) {
              return http.Response(jsonEncode({'message': 'Seller list unavailable'}), 503);
            }
            expect(r.method, 'GET');
            expect(r.url.query, isEmpty);
            expect(r.headers['authorization'], 'Bearer access');
            expect(r.headers['x-commerce-account-uuid'], 'shop');
            data = {
              'items': [
                {'SaleSellerUUID': 'seller', 'Code': '101', 'Name': 'Ana', 'Profile': 'cashier'},
                {'SaleSellerUUID': 'other', 'Code': '102', 'Name': 'Bia', 'Profile': 'seller'},
              ],
              'total': 2,
              'limit': 2,
              'offset': 0,
            };
          } else if (r.url.path.endsWith('/pos/sales')) {
            submitted = body['sale'] as Map;
            data = {'PsaUUID': submitted!['saleUUID'], 'PsaTotal': '1.0000', 'PaymentsJson': []};
          } else if (r.url.path.contains('/pos/sessions/')) {
            data = {'PcsUUID': 'cash', 'PcsStatus': 'open'};
          } else if (r.url.path.endsWith('/seller/pin')) {
            expect(body, {'currentPin': '234567', 'newPin': '456789'});
            data = {};
          } else {
            data = {'PtmUUID': 'terminal', 'PtmName': 'Register', 'PtmOfflineEnabled': 0};
          }
        }
        return http.Response(jsonEncode({'status': 'success', 'data': data}), 200);
      }),
    );
    final c = PosController(PosApi(client), host: host);
    addTearDown(() {
      c.dispose();
      store.close();
    });
    await c.restore();
    expect(c.stage, PosStage.activation);
    await c.activate('ABCD-EFGH', 'Tablet');
    expect(c.stage, PosStage.signIn);
    expect(store.meta('activation'), contains('device'));
    await c.signIn('101', '234567');
    expect(c.needsPin, isTrue);
    expect(paths.where((p) => p.endsWith('/pos/sellers')), isEmpty);
    expect(paths.where((p) => p.contains('/terminals/')), isEmpty);
    expect(await host.readSecret('seller_refresh'), 'refresh');
    await c.changePin('234567', '456789');
    expect(c.needsPin, isFalse);
    expect(c.stage, PosStage.openSession);
    expect(c.sellers.map((s) => s['SaleSellerUUID']), ['seller', 'other']);
    expect(c.saleSellerUuid, isNull); // Null means the authenticated operator.
    c.saleSellerUuid = 'other';
    expect(c.saleSellerUuid, 'other');
    c.session = CashSession.fromJson({'PcsUUID': 'cash', 'PcsStatus': 'open'});
    c.stage = PosStage.selling;
    c.addItem(CatalogItem(uuid: 'item', name: 'Item', price: money('1'), priceSource: 'base'));
    c.addPayment(PaymentEntry(method: PaymentMethod.cash, amount: money('1')));
    expect(await c.finish(), isNotNull);
    expect(submitted!['sellerUUID'], 'other');
    expect(c.saleSellerUuid, isNull);
    c.saleSellerUuid = 'other';
    store.setMeta(
      'sellers',
      jsonEncode([
        {'SaleSellerUUID': 'offline', 'Code': '103', 'Name': 'Cris', 'Profile': 'seller'},
      ]),
    );
    expect(c.sellers.length, 2); // Grant updates cannot overwrite the online list.
    c.connection = ConnectionStatus.unreachable;
    expect(c.sellers.single['SaleSellerUUID'], 'offline');
    expect(c.saleSellerUuid, isNull);
    c.connection = ConnectionStatus.online;
    c.clearSale();
    expect(c.saleSellerUuid, isNull);
    final currentTerminal = c.terminal;
    c.lockNow();
    expect(c.locked, isTrue);
    expect(c.sellers, isEmpty);
    expect(c.terminal, same(currentTerminal));
    expect(client.bearerToken, isNull);
    expect(store.meta('activation'), isNotNull);
    refuseSellers = true;
    await c.signIn('101', '234567');
    await c.changePin('234567', '456789');
    expect(c.stage, PosStage.openSession);
    expect(c.user!.uuid, 'seller');
    expect(client.bearerToken, 'access');
    expect(c.error, isNull);
    expect(c.sellers, isEmpty);
    expect(c.saleSellerUuid, isNull);
    expect(c.connection, ConnectionStatus.online);

    // A sale still submits with operator attribution while the list is unavailable.
    c.session = CashSession.fromJson({'PcsUUID': 'cash', 'PcsStatus': 'open'});
    c.stage = PosStage.selling;
    c.addItem(CatalogItem(uuid: 'item', name: 'Item', price: money('1'), priceSource: 'base'));
    c.addPayment(PaymentEntry(method: PaymentMethod.cash, amount: money('1')));
    expect(await c.finish(), isNotNull);
    expect(submitted!.containsKey('sellerUUID'), isFalse);
    await pumpEventQueue();
    expect(c.error, isNull);
    expect(c.sellers, isEmpty);

    // Both retry triggers are non-blocking and share an in-flight request.
    for (final resume in [false, true]) {
      c.lockNow();
      await c.signIn('101', '234567');
      await c.changePin('234567', '456789');
      final attempts = paths.where((p) => p.endsWith('/pos/sellers')).length;
      refuseSellers = false;
      sellerResponse = Completer<void>();
      if (resume) {
        c.backgrounded();
        c.resumed();
      } else {
        c.clearSale();
      }
      await pumpEventQueue();
      expect(c.busy, isFalse);
      expect(c.stage, PosStage.openSession);
      expect(c.sellers, isEmpty);
      c.resumed();
      c.clearSale();
      await pumpEventQueue();
      expect(paths.where((p) => p.endsWith('/pos/sellers')).length, attempts + 1);
      sellerResponse.complete();
      await pumpEventQueue();
      expect(c.sellers.length, 2);
      expect(c.saleSellerUuid, isNull);
      expect(c.error, isNull);
      sellerResponse = null;
      refuseSellers = true;
    }

    // A late list response cannot repopulate a locked session.
    c.lockNow();
    await c.signIn('101', '234567');
    await c.changePin('234567', '456789');
    refuseSellers = false;
    sellerResponse = Completer<void>();
    c.resumed();
    await pumpEventQueue();
    c.lockNow();
    sellerResponse.complete();
    await pumpEventQueue();
    expect(c.sellers, isEmpty);
    expect(c.stage, PosStage.signIn);
  });
}
