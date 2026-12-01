import 'package:flutter/material.dart';

import '../api/api_client.dart';
import '../core/money.dart';
import '../ui/strings.dart';
import 'seller_area_api.dart';
import 'seller_area_view.dart';

class QuotationView extends StatefulWidget {
  const QuotationView({super.key, required this.api, this.uuid});
  final SellerAreaApi api;
  final String? uuid;
  @override
  State<QuotationView> createState() => _QuotationViewState();
}

class _QuotationViewState extends State<QuotationView> {
  final fields = {
    for (final key in [
      'title',
      'description',
      'currency',
      'customerUUID',
      'validUntil',
      'notes',
    ])
      key: TextEditingController(),
  };
  String? uuid;
  String status = 'draft';
  bool busy = false, unknown = false;
  String? error;
  int revision = 0;
  Map<String, dynamic>? row;
  @override
  void initState() {
    super.initState();
    uuid = widget.uuid;
    fields['currency']!.text = 'BRL';
    if (uuid != null) {
      load();
    }
  }

  @override
  void dispose() {
    for (final field in fields.values) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> run(Future<void> Function() action) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await action();
    } catch (e) {
      if (mounted) {
        error = S.of(context).message('$e');
        if (e is ApiException && e.outcomeUnknown) {
          unknown = true;
          error = areaText(context, 'quotationUnknown');
        }
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> load() => run(() async {
    final data = await widget.api.quotation(uuid!);
    if (!mounted) return;
    applyQuotation(data);
  });

  void applyQuotation(Map<String, dynamic> data) {
    row = data;
    status = '${data['Status']}';
    const columns = {
      'title': 'Title',
      'description': 'Description',
      'currency': 'Currency',
      'customerUUID': 'CustomerUUID',
      'validUntil': 'ValidUntil',
      'notes': 'Notes',
    };
    for (final entry in columns.entries) {
      fields[entry.key]!.text = data[entry.value]?.toString() ?? '';
    }
    if (fields['validUntil']!.text.length > 10) {
      fields['validUntil']!.text = fields['validUntil']!.text.substring(0, 10);
    }
    unknown = false;
    revision++;
  }

  Future<void> save(String nextStatus) => run(() async {
    final title = fields['title']!.text.trim();
    final currency = fields['currency']!.text.trim();
    final valid = fields['validUntil']!.text.trim();
    if (title.isEmpty ||
        title.length > 160 ||
        currency.isEmpty ||
        currency.length > 8 ||
        (valid.isNotEmpty &&
            (DateTime.tryParse(valid) == null ||
                date(DateTime.parse(valid)) != valid))) {
      throw FormatException(areaText(context, 'quotationInvalid'));
    }
    final creating = uuid == null;
    final data = await widget.api.saveQuotation(uuid, {
      for (final entry in fields.entries)
        entry.key: entry.value.text.trim().isEmpty
            ? null
            : entry.value.text.trim(),
      'status': nextStatus,
    });
    if (!mounted) return;
    uuid ??= data?['SaleQuotationUUID']?.toString();
    if (uuid == null) {
      Navigator.pop(context);
      return;
    }
    final fresh = creating && data != null
        ? data
        : await widget.api.quotation(uuid!);
    if (!mounted) return;
    applyQuotation(fresh);
  });
  Future<void> item([Map<String, dynamic>? existing]) async {
    final values = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => QuotationItemDialog(existing: existing, api: widget.api),
    );
    if (values == null || !mounted) return;
    await run(() async {
      final itemUuid = existing?['SaleQuotationItemUUID']?.toString();
      if (values['delete'] == true) {
        await widget.api.deleteItem(uuid!, itemUuid!);
      } else {
        await widget.api.saveItem(uuid!, itemUuid, values);
      }
      if (!mounted) return;
      row = await widget.api.quotation(uuid!);
      if (mounted) {
        status = '${row!['Status']}';
        revision++;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final editable = status == 'draft' && !busy && !unknown;
    return Scaffold(
      appBar: AppBar(
        title: Text(areaText(context, 'quotation')),
        actions: [
          if (uuid != null)
            IconButton(
              tooltip: areaText(context, 'refresh'),
              onPressed: busy ? null : load,
              icon: const Icon(Icons.refresh),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (busy) const LinearProgressIndicator(),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          Text(areaText(context, 'quotation_$status')),
          for (final entry in fields.entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: TextField(
                controller: entry.value,
                enabled: editable,
                maxLines: ['description', 'notes'].contains(entry.key) ? 3 : 1,
                decoration: InputDecoration(
                  labelText: areaText(context, 'quotation_${entry.key}'),
                  border: const OutlineInputBorder(),
                ),
              ),
            ),
          if (row != null)
            Text(
              '${areaText(context, 'total')}: ${row!['Currency']} ${row!['Total']}',
            ),
          Wrap(
            spacing: 12,
            children: [
              FilledButton(
                onPressed: editable ? () => save('draft') : null,
                child: Text(areaText(context, 'saveDraft')),
              ),
              if (uuid != null)
                FilledButton(
                  onPressed: editable ? () => save('sent') : null,
                  child: Text(areaText(context, 'sendQuotation')),
                ),
            ],
          ),
          if (uuid == null) Text(areaText(context, 'saveBeforeItems')),
          if (uuid != null) ...[
            TextButton.icon(
              onPressed: editable ? () => item() : null,
              icon: const Icon(Icons.add),
              label: Text(areaText(context, 'addCatalogItem')),
            ),
            SizedBox(
              height: 360,
              child: SellerList(
                key: ValueKey(revision),
                api: widget.api,
                resource: 'quotations/$uuid/items',
                title: (item) => '${item['Description']}',
                subtitle: (item) =>
                    '${item['Quantity']} × ${item['UnitPrice']} − ${item['Discount']} = ${item['Total']}',
                onTap: editable ? (row) => item(row) : null,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class QuotationItemDialog extends StatefulWidget {
  const QuotationItemDialog({super.key, this.existing, required this.api});
  final SellerAreaApi api;
  final Map<String, dynamic>? existing;
  @override
  State<QuotationItemDialog> createState() => _QuotationItemDialogState();
}

class _QuotationItemDialogState extends State<QuotationItemDialog> {
  final search = TextEditingController();
  final description = TextEditingController();
  final quantity = TextEditingController(text: '1');
  final price = TextEditingController();
  final discount = TextEditingController(text: '0');
  String? product;
  String? error;
  SellerPage? page;
  String query = '';
  List<Map<String, dynamic>> products = [];
  bool busy = false;
  @override
  void initState() {
    super.initState();
    final row = widget.existing;
    if (row != null) {
      product = row['ProductUUID']?.toString();
      description.text = '${row['Description'] ?? ''}';
      quantity.text = '${row['Quantity']}';
      price.text = '${row['UnitPrice']}';
      discount.text = '${row['Discount']}';
    }
  }

  @override
  void dispose() {
    for (final field in [search, description, quantity, price, discount]) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> find({int offset = 0}) async {
    if (offset == 0) query = search.text.trim();
    setState(() {
      busy = true;
      error = null;
      products = [];
      page = null;
    });
    try {
      final found = await widget.api.list(
        'catalog',
        offset: offset,
        filters: {'search': query},
      );
      if (mounted) {
        setState(() {
          page = found;
          products = found.items;
        });
      }
    } catch (e) {
      if (mounted) setState(() => error = S.of(context).message('$e'));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void save() {
    final raw = [quantity.text.trim(), price.text.trim(), discount.text.trim()];
    if (raw.any((value) => !RegExp(r'^\d+(?:[.,]\d{1,2})?$').hasMatch(value))) {
      setState(() => error = areaText(context, 'itemInvalid'));
      return;
    }
    final values = raw.map((value) => Decimal.parse(value, 2)).toList();
    if (product == null ||
        !values[0].isPositive ||
        values[2] > values[0] * values[1]) {
      setState(() => error = areaText(context, 'itemInvalid'));
      return;
    }
    Navigator.pop(context, {
      'productUUID': product,
      'description': description.text.trim(),
      'quantity': values[0].rescale(2).toString(),
      'unitPrice': values[1].rescale(2).toString(),
      'discount': values[2].rescale(2).toString(),
    });
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(areaText(context, 'quotationItem')),
    content: SizedBox(
      width: 480,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: search,
              onSubmitted: (_) => busy ? null : find(),
              decoration: InputDecoration(
                labelText: areaText(context, 'searchCatalog'),
                suffixIcon: IconButton(
                  tooltip: areaText(context, 'search'),
                  onPressed: busy ? null : () => find(),
                  icon: const Icon(Icons.search),
                ),
              ),
            ),
            if (busy) const LinearProgressIndicator(),
            for (final item in products)
              ListTile(
                title: Text('${item['Name']}'),
                subtitle: Text(
                  '${item['Code'] ?? ''} · ${item['Currency']} ${item['Price']}',
                ),
                onTap: () => setState(() {
                  product = item['ProductUUID']?.toString();
                  description.text = '${item['Name']}';
                  price.text = Decimal.parse('${item['Price']}', 2).toString();
                  products = [];
                  page = null;
                }),
              ),
            if (page != null) ...[
              if (products.isEmpty) Text(areaText(context, 'noResults')),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconButton(
                    tooltip: areaText(context, 'previousPage'),
                    onPressed: busy || page!.offset == 0
                        ? null
                        : () => find(
                            offset: (page!.offset - page!.limit).clamp(
                              0,
                              page!.offset,
                            ),
                          ),
                    icon: const Icon(Icons.chevron_left),
                  ),
                  IconButton(
                    tooltip: areaText(context, 'nextPage'),
                    onPressed: busy || !page!.hasMore
                        ? null
                        : () => find(offset: page!.offset + page!.limit),
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ),
            ],
            for (final entry in {
              'description': description,
              'quantity': quantity,
              'unitPrice': price,
              'discount': discount,
            }.entries)
              TextField(
                controller: entry.value,
                keyboardType: entry.key == 'description'
                    ? TextInputType.text
                    : const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: areaText(context, 'item_${entry.key}'),
                ),
              ),
            if (error != null)
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
    ),
    actions: [
      if (widget.existing != null)
        TextButton(
          onPressed: () =>
              Navigator.pop(context, <String, dynamic>{'delete': true}),
          child: Text(areaText(context, 'delete')),
        ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(areaText(context, 'cancel')),
      ),
      FilledButton(
        onPressed: busy ? null : save,
        child: Text(areaText(context, 'save')),
      ),
    ],
  );
}
