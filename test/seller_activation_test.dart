import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mnscloud_pos/src/api/api_client.dart';
import 'package:mnscloud_pos/src/api/pos_api.dart';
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
    expect(paths.where((p) => p.contains('/terminals/')), isEmpty);
    expect(await host.readSecret('seller_refresh'), 'refresh');
    await c.changePin('234567', '456789');
    expect(c.needsPin, isFalse);
    expect(c.stage, PosStage.openSession);
    final currentTerminal = c.terminal;
    c.lockNow();
    expect(c.locked, isTrue);
    expect(c.terminal, same(currentTerminal));
    expect(client.bearerToken, isNull);
    expect(store.meta('activation'), isNotNull);
  });
}
