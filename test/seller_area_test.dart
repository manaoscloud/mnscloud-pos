import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mnscloud_pos/src/offline/device_host.dart';
import 'package:mnscloud_pos/src/offline/sqlite_store.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mnscloud_pos/src/api/api_client.dart';
import 'package:mnscloud_pos/src/seller_area/personal_session.dart';
import 'package:mnscloud_pos/src/seller_area/seller_area_api.dart';
import 'package:mnscloud_pos/src/seller_area/seller_area_view.dart';
import 'package:mnscloud_pos/src/seller_area/quotation_view.dart';

class WebClient extends ApiClient {
  WebClient(http.Client client)
    : super(baseUrl: 'https://example.test/api/v1', client: client);
  @override
  bool get isWebClient => true;
}

http.Response response(Object? data) =>
    http.Response(jsonEncode({'data': data}), 200);
Map<String, dynamic> grant({
  bool change = false,
  String seller = '11111111111141118111111111111111',
}) => {
  'accessToken': 'test-access',
  'refreshToken': 'must-not-be-used-on-web',
  'session': {
    'Kind': 'personal',
    'SaleSellerUUID': seller,
    'TenantUUID': '22222222222242228222222222222222',
    'CommerceAccountUUID': '33333333333343338333333333333333',
    'SessionUUID': '44444444444444448444444444444444',
    'Name': 'Test seller',
    'PasswordMustChange': change ? 1 : 0,
  },
};
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('native personal refresh uses secure storage independently of terminal secret', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = SqliteOfflineStore.open(':memory:');
    addTearDown(store.close);
    final host = DeviceHost.over(store);
    await host.writeSecret('seller_refresh', 'terminal-refresh');
    var refreshCount = 0;
    final client = ApiClient(
      baseUrl: 'https://example.test/api/v1',
      client: MockClient((request) async {
        if (request.url.path.endsWith('/signout')) return response(null);
        if (request.url.path.endsWith('/refresh')) {
          refreshCount++;
          expect(jsonDecode(request.body)['refreshToken'], 'native-refresh');
        }
        return response({...grant(), 'refreshToken': 'native-refresh'});
      }),
    );
    final first = PersonalSession(client, host: host);
    await first.signIn('ABCDEFGH', 'password');
    expect(client.refreshToken, 'native-refresh');
    first.dispose();
    final reopened = PersonalSession(client, host: host);
    expect(await reopened.refresh(), isTrue);
    expect(refreshCount, 1);
    await reopened.signOut();
    expect(await reopened.refresh(), isFalse);
    expect(await host.readSecret('seller_refresh'), 'terminal-refresh');
    reopened.dispose();
  });

  test('native sign-in fails closed without secure storage', () async {
    var requests = 0;
    final session = PersonalSession(
      ApiClient(
        client: MockClient((_) async {
          requests++;
          return response(grant());
        }),
      ),
    );
    await expectLater(session.signIn('ABCDEFGH', 'password'), throwsStateError);
    expect(requests, 0);
    session.dispose();
  });

  test('personal web sends no refresh secret or device headers; password revokes locally', () async {
    final requests = <http.Request>[];
    final client = WebClient(
      MockClient((request) async {
        requests.add(request);
        expect(
          request.headers.keys.any(
            (name) => name.toLowerCase().startsWith('x-device'),
          ),
          isFalse,
        );
        if (request.url.path.endsWith('/password')) return response(null);
        return response(grant(change: true));
      }),
    );
    final session = PersonalSession(client);
    await session.signIn(' abcd - efgh ', 'temporary-password');
    expect(jsonDecode(requests.first.body), {
      'loginCode': 'ABCDEFGH',
      'password': 'temporary-password',
      'clientKind': 'web',
    });
    expect(session.mustChange, isTrue);
    expect(client.refreshToken, isNull);
    expect(await session.refresh(), isTrue);
    expect(jsonDecode(requests.last.body), isEmpty);
    await session.password('temporary-password', 'different-password');
    expect(session.state, isNull);
    expect(client.bearerToken, isNull);
    expect(requests.last.url.path, endsWith('/personal/password'));
    session.dispose();
  });

  test(
    'refresh accepts compact UUID equivalence but refuses switched identity',
    () async {
      var seller = '11111111111141118111111111111111';
      final client = WebClient(
        MockClient((_) async => response(grant(seller: seller))),
      );
      final session = PersonalSession(client);
      await session.signIn('ABCDEFGH', 'password');
      seller = '11111111-1111-4111-8111-111111111111';
      expect(await session.refresh(), isTrue);
      seller = '99999999999949998999999999999999';
      expect(await session.refresh(), isFalse);
      expect(client.bearerToken, isNull);
      session.dispose();
    },
  );

  test('concurrent expired reads rotate personal session once', () async {
    var refreshes = 0;
    final client = WebClient(
      MockClient((request) async {
        if (request.url.path.endsWith('/refresh')) {
          refreshes++;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        return response(grant());
      }),
    );
    final session = PersonalSession(client);
    await Future.wait([session.refresh(), session.refresh()]);
    expect(refreshes, 1);
    session.dispose();
  });

  test(
    'password validation counts UTF-8 bytes and requires a different password',
    () {
      expect(PersonalSession.validPassword('old', '1234567890'), isTrue);
      expect(
        PersonalSession.validPassword('1234567890', '1234567890'),
        isFalse,
      );
      expect(
        PersonalSession.validPassword('old', List.filled(19, '😀').join()),
        isFalse,
      );
      expect(PersonalSession.validPassword('old', 'short'), isFalse);
    },
  );

  test('area preserves empty-page totals, signed queries, exact decimals and DELETE', () async {
    final requests = <http.Request>[];
    final client = ApiClient(
      baseUrl: 'https://example.test/api/v1',
      client: MockClient((request) async {
        requests.add(request);
        if (request.method == 'GET') {
          return response({
            'items': [],
            'total': 51,
            'limit': 50,
            'offset': 100,
          });
        }
        return response(null);
      }),
    );
    client.deviceSigner = (method, uri, body) async => {
      'X-Device-Signature': '$method ${uri.query} $body',
    };
    final api = SellerAreaApi(client);
    final page = await api.list(
      'sales',
      offset: 100,
      filters: {'from': '2026-01-01', 'until': '2026-01-31'},
    );
    expect(page.total, 51);
    expect(page.items, isEmpty);
    expect(requests.first.url.queryParameters['offset'], '100');
    expect(
      requests.first.headers['X-Device-Signature'],
      contains('until=2026-01-31'),
    );
    expect(
      await api.saveQuotation(null, {
        'title': 'Draft',
        'currency': 'BRL',
        'status': 'draft',
      }),
      isNull,
    );
    await api.saveItem('q', 'i', {
      'quantity': '1.25',
      'unitPrice': '0.10',
      'discount': '0.00',
    });
    expect(jsonDecode(requests.last.body)['unitPrice'], '0.10');
    await api.deleteItem('q', 'i');
    expect(requests.last.method, 'DELETE');
    expect(requests.last.url.path, endsWith('/quotations/q/items/i'));
  });

  for (final terminal in [false, true]) {
    testWidgets(
      'create and catalog paging in ${terminal ? 'terminal' : 'personal'} mode',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 1400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final requests = <http.Request>[];
        final quotation = {
          'SaleQuotationUUID': 'created-q',
          'Title': 'Server title',
          'Status': 'draft',
          'Currency': 'BRL',
          'Total': '0.00',
          'Description': 'Server description',
        };
        final client = WebClient(
          MockClient((request) async {
            requests.add(request);
            expect(request.headers['Authorization'], 'Bearer seller-session');
            expect(request.headers.containsKey('X-Device-Signature'), terminal);
            final path = request.url.path;
            if (path.endsWith('/catalog')) {
              expect(request.url.queryParameters['limit'], '50');
              final offset = int.parse(request.url.queryParameters['offset']!);
              return response({
                'items': [
                  {
                    'ProductUUID': 'product-$offset',
                    'Name': 'Product $offset',
                    'Code': 'SKU-$offset',
                    'Price': '12.34',
                    'Currency': 'BRL',
                    'UnitUUID': 'unit',
                    'Unit': 'UN',
                    'Barcode': '123',
                  },
                ],
                'limit': 50,
                'offset': offset,
                'hasMore': offset == 0,
                'total': offset == 0 ? null : 51,
              });
            }
            if (request.method == 'POST' && path.endsWith('/quotations')) {
              return response(quotation);
            }
            if (path.endsWith('/created-q')) return response(quotation);
            return response({
              'items': [],
              'total': 0,
              'limit': 50,
              'offset': 0,
            });
          }),
        );
        client.bearerToken = 'seller-session';
        if (terminal) {
          client.deviceSigner = (method, uri, body) async => {
            'X-Device-Signature': 'signed',
          };
        }
        await tester.pumpWidget(
          MaterialApp(home: SellerAreaView(api: SellerAreaApi(client))),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Quotations'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('New quotation'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).first, 'Draft');
        await tester.tap(find.text('Save draft'));
        await tester.pumpAndSettle();
        expect(find.text('Server title'), findsOneWidget);
        expect(
          requests.where(
            (r) => r.method == 'GET' && r.url.path.endsWith('/created-q'),
          ),
          isEmpty,
        );
        expect(
          requests.any((r) => r.url.path.endsWith('/created-q/items')),
          isTrue,
        );
        await tester.tap(find.byIcon(Icons.add).last);
        await tester.pumpAndSettle();
        final dialog = find.byType(QuotationItemDialog);
        final fields = find.descendant(
          of: dialog,
          matching: find.byType(TextField),
        );
        await tester.enterText(fields.first, 'coffee & tea');
        await tester.tap(
          find.descendant(of: dialog, matching: find.byIcon(Icons.search)),
        );
        await tester.pumpAndSettle();
        expect(find.text('Product 0'), findsOneWidget);
        await tester.tap(
          find.descendant(
            of: dialog,
            matching: find.byIcon(Icons.chevron_right),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Product 50'), findsOneWidget);
        expect(
          tester
              .widget<IconButton>(
                find.descendant(
                  of: dialog,
                  matching: find.widgetWithIcon(
                    IconButton,
                    Icons.chevron_right,
                  ),
                ),
              )
              .onPressed,
          isNull,
        );
        await tester.tap(
          find.descendant(
            of: dialog,
            matching: find.byIcon(Icons.chevron_left),
          ),
        );
        await tester.pumpAndSettle();
        await tester.enterText(fields.first, 'new search');
        await tester.tap(
          find.descendant(of: dialog, matching: find.byIcon(Icons.search)),
        );
        await tester.pumpAndSettle();
        final catalogRequests = requests
            .where((r) => r.url.path.endsWith('/catalog'))
            .toList();
        expect(catalogRequests.map((r) => r.url.queryParameters['offset']), [
          '0',
          '50',
          '0',
          '0',
        ]);
        expect(
          catalogRequests[1].url.queryParameters['search'],
          'coffee & tea',
        );
        expect(
          catalogRequests.last.url.queryParameters['search'],
          'new search',
        );
        await tester.tap(find.text('Product 0'));
        await tester.pumpAndSettle();
        expect(find.text('12.34'), findsOneWidget);
        await tester.tap(
          find.descendant(of: dialog, matching: find.text('Save')),
        );
        await tester.pumpAndSettle();
        final write = requests.singleWhere(
          (r) => r.method == 'POST' && r.url.path.endsWith('/created-q/items'),
        );
        expect(jsonDecode(write.body), {
          'productUUID': 'product-0',
          'description': 'Product 0',
          'quantity': '1.00',
          'unitPrice': '12.34',
          'discount': '0.00',
        });
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final width in [390.0, 1280.0]) {
    testWidgets('seller area tabs and quotation editor fit $width', (
      tester,
    ) async {
      tester.view.resetPhysicalSize();
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final client = WebClient(
        MockClient(
          (request) async =>
              response({'items': [], 'total': 0, 'limit': 50, 'offset': 0}),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(home: SellerAreaView(api: SellerAreaApi(client))),
      );
      await tester.pumpAndSettle();
      expect(find.text('My sales'), findsOneWidget);
      await tester.tap(find.text('Quotations'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('New quotation'));
      await tester.pumpAndSettle();
      expect(find.byType(QuotationView), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('sent quotation is read-only and preserves server status', (
    tester,
  ) async {
    var writes = 0;
    final client = WebClient(
      MockClient((request) async {
        if (request.method != 'GET') writes++;
        return response(
          request.url.path.endsWith('/items')
              ? {'items': [], 'total': 0, 'limit': 50, 'offset': 0}
              : {
                  'SaleQuotationUUID': 'q',
                  'Title': 'Sent',
                  'Currency': 'BRL',
                  'Status': 'sent',
                  'Total': '1.00',
                },
        );
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: QuotationView(api: SellerAreaApi(client), uuid: 'q'),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField).first).enabled,
      isFalse,
    );
    expect(writes, 0);
  });
}
