import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mnscloud_pos/src/api/api_client.dart';
import 'package:mnscloud_pos/src/api/pos_api.dart';
import 'package:mnscloud_pos/src/state/pos_controller.dart';

void main() {
  for (final mismatch in ['seller', 'session', 'tenant', 'none']) {
    test('refresh checks $mismatch before applying identity or tokens', () async {
      late ApiClient client;
      client = ApiClient(
        baseUrl: 'https://pos.test/api/v1',
        client: MockClient((r) async {
          final refresh = r.url.path.endsWith('/refresh');
          if (refresh) expect(client.bearerToken, 'original');
          return http.Response(
            jsonEncode({
              'data': {
                'accessToken': refresh ? 'rotated' : 'original',
                'session': {
                  'SaleSellerUUID': refresh && mismatch == 'seller' ? 'other' : 'seller',
                  'SessionUUID': refresh && mismatch == 'session' ? 'other' : 'session',
                  'TenantUUID': refresh && mismatch == 'tenant' ? 'other' : 'tenant',
                },
              },
            }),
            200,
          );
        }),
      );
      final c = PosController(PosApi(client));
      addTearDown(c.dispose);
      await c.signIn('101', '234567');
      c.pendingSale = {'saleUUID': 'pending'};
      expect(await client.onSessionExpired!(), mismatch == 'none');
      expect(c.pendingSale!['saleUUID'], 'pending');
      if (mismatch == 'none') {
        expect(c.user!.uuid, 'seller');
        expect(client.bearerToken, 'rotated');
      } else {
        expect(c.locked, isTrue);
        expect(c.stage, PosStage.signIn);
        expect(c.user, isNull);
        expect(client.bearerToken, isNull);
        expect(client.refreshToken, isNull);
      }
    });
  }
}
