import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mnscloud_pos/src/api/api_client.dart';
import 'package:mnscloud_pos/src/api/pos_api.dart';
import 'package:mnscloud_pos/src/offline/p256.dart';

void main() {
  test('seller session PascalCase fields and forced PIN change', () {
    final grant = PosSessionGrant.fromData({
      'accessToken': 'access',
      'session': {
        'SaleSellerUUID': 'seller',
        'Name': 'Ana',
        'Profile': 'cashier',
        'PinMustChange': 1,
        'TenantUUID': 'tenant',
        'CommerceAccountUUID': 'shop',
        'TerminalUUID': 'terminal',
      },
    });
    expect(grant.user.uuid, 'seller');
    expect(grant.user.name, 'Ana');
    expect(grant.pinMustChange, isTrue);
    expect(grant.profile, 'cashier');
    expect(grant.terminalUuid, 'terminal');
  });
  test('seller endpoints, signature on auth, query and fiscal; renewal uses a fresh counter', () async {
    final requests = <http.Request>[];
    var counter = 0;
    var firstRead = true;
    final client = ApiClient(
      baseUrl: 'https://pos.test/api/v1',
      client: MockClient((request) async {
        requests.add(request);
        if (request.url.path.endsWith('/catalog') && firstRead) {
          firstRead = false;
          return http.Response('{"error":"expired","code":"POS_SELLER_SESSION_INVALID"}', 401);
        }
        if (request.url.path.contains('/auth/seller/')) {
          return http.Response(
            jsonEncode({
              'data': {
                'accessToken': 'a',
                'refreshToken': 'r',
                'session': {'SaleSellerUUID': 's', 'Name': 'Seller'},
              },
            }),
            200,
          );
        }
        return http.Response('{"data":{}}', 200);
      }),
    );
    client.deviceSigner = (method, uri, body) async => {
      'X-Device-Counter': '${++counter}',
      'X-Device-Signature': deviceSignedPath(uri)!,
    };
    final api = PosApi(client);
    await api.signIn('101', '234567');
    client.onSessionExpired = () async {
      await api.refresh();
      return true;
    };
    await client.get('pos/terminals/t/catalog', {'search': 'A B'});
    await client.post('fiscal/pos-sales/s/nfce', {});
    expect(jsonDecode(requests.first.body), {'sellerCode': '101', 'pin': '234567', 'clientKind': 'native'});
    expect(requests.map((r) => r.headers['x-device-counter']), ['1', '2', '3', '4', '5']);
    expect(requests.last.headers['authorization'], 'Bearer a');
    expect(requests.last.headers['x-device-signature'], '/fiscal/pos-sales/s/nfce');
    expect(requests[1].headers['x-device-signature'], '/pos/terminals/t/catalog?search=A+B');
    await api.signOut();
    expect(requests.last.url.path, '/api/v1/pos/auth/seller/signout');
  });
  test('override is attached to its action and never reused after an unknown result', () async {
    var submissions = 0;
    final client = ApiClient(
      baseUrl: 'https://pos.test/api/v1',
      client: MockClient((request) async {
        if (request.method == 'POST') {
          submissions++;
          expect(request.headers['x-pos-override'], 'once');
          return http.Response('{"error":"lost"}', 503);
        }
        return http.Response('{"error":"not found"}', 404);
      }),
    );
    final outcome = await PosApi(client).submitSale({'saleUUID': 'same'}, overrideToken: 'once');
    expect(outcome.pending, isTrue);
    expect(submissions, 1);
  });
}
