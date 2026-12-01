import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnscloud_pos/src/seller_area/seller_area_api.dart';
import 'package:mnscloud_pos/src/seller_area/seller_widgets.dart';
import 'package:mnscloud_pos/src/ui/form_widgets.dart';

void main() {
  testWidgets('paging clamps previous offset and preserves optional controls', (
    tester,
  ) async {
    final offsets = <int>[];
    var refreshes = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SellerPaging(
            page: SellerPage.fromData({
              'items': [],
              'offset': 20,
              'limit': 50,
              'total': null,
              'hasMore': true,
            }),
            onPage: offsets.add,
            showPosition: true,
            onRefresh: () => refreshes++,
          ),
        ),
      ),
    );
    expect(find.text('20 / …'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.chevron_left));
    await tester.tap(find.byIcon(Icons.chevron_right));
    await tester.tap(find.byIcon(Icons.refresh));
    expect(offsets, [0, 70]);
    expect(refreshes, 1);
  });

  testWidgets('paging disables boundaries and busy navigation', (tester) async {
    for (final busy in [false, true]) {
      final offsets = <int>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SellerPaging(
              page: SellerPage.fromData({
                'items': [],
                'offset': busy ? 50 : 0,
                'limit': 50,
                'total': 100,
                'hasMore': busy,
              }),
              busy: busy,
              onPage: offsets.add,
            ),
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.chevron_left));
      await tester.tap(find.byIcon(Icons.chevron_right));
      expect(offsets, isEmpty);
      expect(find.byIcon(Icons.refresh), findsNothing);
      expect(
        tester
            .widgetList<IconButton>(find.byType(IconButton))
            .every((button) => button.onPressed == null),
        isTrue,
      );
    }
  });

  testWidgets('secret field preserves input and secure keyboard settings', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SecretField(
            controller: controller,
            label: 'PIN',
            keyboardType: TextInputType.number,
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), '1234');
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(controller.text, '1234');
    expect(field.obscureText, isTrue);
    expect(field.autocorrect, isFalse);
    expect(field.enableSuggestions, isFalse);
    expect(field.keyboardType, TextInputType.number);
  });
}
