import '../api/api_client.dart';

/// Server projections retain the published column names, including compact UUIDs.
class SellerPage {
  SellerPage.fromData(dynamic data)
    : items = (data['items'] as List)
          .map((row) => Map<String, dynamic>.from(row as Map))
          .toList(),
      total = data['total'] == null ? null : int.parse('${data['total']}'),
      hasMore =
          data['hasMore'] as bool? ??
          (int.parse('${data['offset']}') + int.parse('${data['limit']}') <
              int.parse('${data['total']}')),
      limit = int.parse('${data['limit']}'),
      offset = int.parse('${data['offset']}');
  final List<Map<String, dynamic>> items;
  final int? total;
  final int limit, offset;
  final bool hasMore;
}

class SellerAreaApi {
  SellerAreaApi(this.client);
  final ApiClient client;

  Future<SellerPage> list(
    String resource, {
    int offset = 0,
    Map<String, String> filters = const {},
  }) async => SellerPage.fromData(
    await client.get('pos/me/$resource', {
      ...filters,
      'limit': '50',
      'offset': '$offset',
    }),
  );

  Future<Map<String, dynamic>> quotation(String uuid) async =>
      Map<String, dynamic>.from(
        await client.get('pos/me/quotations/$uuid') as Map,
      );

  Future<Map<String, dynamic>?> saveQuotation(
    String? uuid,
    Map<String, dynamic> values,
  ) async {
    final data = uuid == null
        ? await client.post('pos/me/quotations', values)
        : await client.put('pos/me/quotations/$uuid', values);
    return data == null ? null : Map<String, dynamic>.from(data as Map);
  }

  Future<void> saveItem(
    String quotation,
    String? item,
    Map<String, dynamic> values,
  ) async {
    final path = 'pos/me/quotations/$quotation/items';
    if (item == null) {
      await client.post(path, values);
    } else {
      await client.put('$path/$item', values);
    }
  }

  Future<void> deleteItem(String quotation, String item) async =>
      client.delete('pos/me/quotations/$quotation/items/$item');
}
