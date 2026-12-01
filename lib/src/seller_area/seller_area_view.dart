import 'package:flutter/material.dart';

import '../api/api_client.dart';
import '../state/pos_controller.dart';
import '../ui/strings.dart';
import 'personal_session.dart';
import 'seller_area_api.dart';
import 'quotation_view.dart';

String areaText(BuildContext context, String key) => S.of(context).t(key);

Future<void> openPersonalArea(BuildContext context, PosController controller) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PersonalAreaView(controller: controller),
      ),
    );

Future<void> openTerminalArea(BuildContext context, PosController controller) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            SellerAreaView(api: SellerAreaApi(controller.api.client)),
      ),
    );

class PersonalAreaView extends StatefulWidget {
  const PersonalAreaView({super.key, required this.controller});
  final PosController controller;
  @override
  State<PersonalAreaView> createState() => _PersonalAreaViewState();
}

class _PersonalAreaViewState extends State<PersonalAreaView> {
  late final session = PersonalSession(
    ApiClient(baseUrl: widget.controller.api.client.baseUrl),
    host: widget.controller.host,
  );
  final code = TextEditingController();
  final password = TextEditingController();
  final next = TextEditingController();
  final confirmation = TextEditingController();
  bool busy = true;
  String? error;
  @override
  void initState() {
    super.initState();
    session.addListener(changed);
    session.refresh().whenComplete(() {
      if (mounted) setState(() => busy = false);
    });
  }

  void changed() {
    if (!mounted) return;
    if (session.state == null || session.mustChange) {
      final route = ModalRoute.of(context);
      Navigator.of(context).popUntil((candidate) => candidate == route);
    }
    setState(() {});
  }

  @override
  void dispose() {
    session.removeListener(changed);
    session.dispose();
    for (final field in [code, password, next, confirmation]) {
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
      if (mounted) error = S.of(context).message(e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (session.state != null && !session.mustChange) {
      return SellerAreaView(
        api: SellerAreaApi(session.client),
        onSignOut: () => session.signOut(),
        name: session.state!['Name']?.toString(),
      );
    }
    final change = session.mustChange;
    return Scaffold(
      appBar: AppBar(title: Text(areaText(context, 'sellerArea'))),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(24),
            children: [
              Text(
                areaText(
                  context,
                  change ? 'personalPasswordRequired' : 'personalAccessHelp',
                ),
              ),
              const SizedBox(height: 16),
              if (!change)
                TextField(
                  controller: code,
                  enabled: !busy,
                  decoration: InputDecoration(
                    labelText: areaText(context, 'loginCode'),
                  ),
                ),
              TextField(
                controller: password,
                enabled: !busy,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: areaText(
                    context,
                    change ? 'currentPassword' : 'password',
                  ),
                ),
              ),
              if (change) ...[
                TextField(
                  controller: next,
                  enabled: !busy,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: areaText(context, 'newPassword'),
                  ),
                ),
                TextField(
                  controller: confirmation,
                  enabled: !busy,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: areaText(context, 'confirmPassword'),
                  ),
                ),
              ],
              if (error != null)
                Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              const SizedBox(height: 20),
              if (busy) const LinearProgressIndicator(),
              FilledButton(
                onPressed: busy
                    ? null
                    : () => run(() async {
                        if (change) {
                          if (!PersonalSession.validPassword(
                                password.text,
                                next.text,
                              ) ||
                              next.text != confirmation.text) {
                            throw FormatException(
                              areaText(context, 'personalPasswordRules'),
                            );
                          }
                          await session.password(password.text, next.text);
                        } else {
                          await session.signIn(code.text, password.text);
                        }
                        password.clear();
                        next.clear();
                        confirmation.clear();
                      }),
                child: Text(
                  areaText(context, change ? 'changePassword' : 'signIn'),
                ),
              ),
              if (change)
                TextButton(
                  onPressed: busy ? null : () => run(session.signOut),
                  child: Text(areaText(context, 'signOut')),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class SellerAreaView extends StatefulWidget {
  const SellerAreaView({
    super.key,
    required this.api,
    this.onSignOut,
    this.name,
  });
  final SellerAreaApi api;
  final Future<void> Function()? onSignOut;
  final String? name;
  @override
  State<SellerAreaView> createState() => _SellerAreaViewState();
}

class _SellerAreaViewState extends State<SellerAreaView> {
  int tab = 0;
  DateTimeRange? period;
  String search = '';
  String? status;
  bool signingOut = false;
  int revision = 0;
  Future<void> edit([Map<String, dynamic>? quotation]) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => QuotationView(
          api: widget.api,
          uuid: quotation?['SaleQuotationUUID']?.toString(),
        ),
      ),
    );
    if (mounted) setState(() => revision++);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.name ?? areaText(context, 'sellerArea')),
      actions: [
        if (widget.onSignOut != null)
          IconButton(
            tooltip: areaText(context, 'signOut'),
            icon: const Icon(Icons.logout),
            onPressed: signingOut
                ? null
                : () async {
                    setState(() => signingOut = true);
                    try {
                      await widget.onSignOut!();
                    } catch (e) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text(S.of(context).message('$e'))),
                        );
                      }
                    } finally {
                      if (mounted) setState(() => signingOut = false);
                    }
                  },
          ),
      ],
    ),
    bottomNavigationBar: NavigationBar(
      selectedIndex: tab,
      onDestinationSelected: (value) => setState(() => tab = value),
      destinations: [
        NavigationDestination(
          icon: const Icon(Icons.receipt_long),
          label: areaText(context, 'mySales'),
        ),
        NavigationDestination(
          icon: const Icon(Icons.payments),
          label: areaText(context, 'myCommissions'),
        ),
        NavigationDestination(
          icon: const Icon(Icons.description),
          label: areaText(context, 'quotations'),
        ),
      ],
    ),
    body: Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(8),
          child: Text(areaText(context, 'areaOnlineOnly')),
        ),
        if (tab == 0)
          Wrap(
            children: [
              TextButton.icon(
                icon: const Icon(Icons.date_range),
                label: Text(
                  period == null
                      ? areaText(context, 'period')
                      : '${date(period!.start)} — ${date(period!.end)}',
                ),
                onPressed: () async {
                  final value = await showDateRangePicker(
                    context: context,
                    firstDate: DateTime(2000),
                    lastDate: DateTime.now(),
                    initialDateRange: period,
                  );
                  if (value != null && mounted) setState(() => period = value);
                },
              ),
              if (period != null)
                IconButton(
                  tooltip: areaText(context, 'clear'),
                  onPressed: () => setState(() => period = null),
                  icon: const Icon(Icons.clear),
                ),
            ],
          ),
        if (tab == 2)
          Padding(
            padding: const EdgeInsets.all(8),
            child: Wrap(
              spacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SizedBox(
                  width: 220,
                  child: TextField(
                    decoration: InputDecoration(
                      labelText: areaText(context, 'search'),
                    ),
                    onSubmitted: (v) => setState(() => search = v),
                  ),
                ),
                DropdownButton<String>(
                  value: status ?? '',
                  items: [
                    DropdownMenuItem(
                      value: '',
                      child: Text(areaText(context, 'all')),
                    ),
                    for (final value in [
                      'draft',
                      'sent',
                      'accepted',
                      'rejected',
                      'expired',
                      'cancelled',
                    ])
                      DropdownMenuItem(
                        value: value,
                        child: Text(areaText(context, 'quotation_$value')),
                      ),
                  ],
                  onChanged: (v) => setState(() => status = v),
                ),
                FilledButton.icon(
                  onPressed: () => edit(),
                  icon: const Icon(Icons.add),
                  label: Text(areaText(context, 'newQuotation')),
                ),
              ],
            ),
          ),
        Expanded(
          child: SellerList(
            key: ValueKey('$tab/$period/$search/$status/$revision'),
            api: widget.api,
            resource: ['sales', 'commissions', 'quotations'][tab],
            filters: {
              if (tab == 0 && period != null) ...{
                'from': date(period!.start),
                'until': date(period!.end),
              },
              if (tab == 2 && search.isNotEmpty) 'search': search,
              if (tab == 2 && status != null && status!.isNotEmpty)
                'status': status!,
            },
            title: (row) => tab == 0
                ? '${row['SaleID']} · ${row['Total']}'
                : tab == 1
                ? '${row['ScyUUID']}'
                : '${row['Number'] ?? ''} · ${row['Title']}',
            subtitle: (row) => tab == 0
                ? '${row['OccurredAt']} · ${row['Role']} · ${row['PaymentState']} · ${row['CommercialState']}'
                : tab == 1
                ? areaText(context, 'commissionIdentifiersOnly')
                : '${areaText(context, 'quotation_${row['Status']}')} · ${row['Currency']} ${row['Total']}',
            onTap: tab == 0
                ? null
                : (row) {
                    if (tab == 2) {
                      edit(row);
                      return;
                    }
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                          appBar: AppBar(
                            title: Text(areaText(context, 'commissionEntries')),
                          ),
                          body: SellerList(
                            api: widget.api,
                            resource: 'commissions/${row['ScyUUID']}/entries',
                            title: (entry) => '${entry['SceUUID']}',
                            subtitle: (entry) =>
                                '${areaText(context, 'sale')}: ${entry['PosSalePsaUUID']}\n${areaText(context, 'product')}: ${entry['SaleProductSprUUID']}\n${entry['PosSaleItemPsiUUID']}',
                          ),
                        ),
                      ),
                    );
                  },
          ),
        ),
      ],
    ),
  );
}

String date(DateTime value) => value.toIso8601String().substring(0, 10);

class SellerList extends StatefulWidget {
  const SellerList({
    super.key,
    required this.api,
    required this.resource,
    required this.title,
    required this.subtitle,
    this.filters = const {},
    this.onTap,
  });
  final SellerAreaApi api;
  final String resource;
  final Map<String, String> filters;
  final String Function(Map<String, dynamic>) title, subtitle;
  final void Function(Map<String, dynamic>)? onTap;
  @override
  State<SellerList> createState() => _SellerListState();
}

class _SellerListState extends State<SellerList> {
  int offset = 0;
  late Future<SellerPage> page = load();
  Future<SellerPage> load() =>
      widget.api.list(widget.resource, offset: offset, filters: widget.filters);
  void reload([int? next]) => setState(() {
    offset = next ?? offset;
    page = load();
  });
  @override
  Widget build(BuildContext context) => FutureBuilder<SellerPage>(
    future: page,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const Center(child: CircularProgressIndicator());
      }
      if (snapshot.hasError) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                S.of(context).message('${snapshot.error}'),
                textAlign: TextAlign.center,
              ),
              TextButton(
                onPressed: reload,
                child: Text(areaText(context, 'retry')),
              ),
            ],
          ),
        );
      }
      final data = snapshot.requireData;
      return Column(
        children: [
          Expanded(
            child: data.items.isEmpty
                ? Center(child: Text(areaText(context, 'noResults')))
                : ListView.builder(
                    itemCount: data.items.length,
                    itemBuilder: (context, index) {
                      final row = data.items[index];
                      return ListTile(
                        title: Text(widget.title(row)),
                        subtitle: Text(widget.subtitle(row)),
                        onTap: widget.onTap == null
                            ? null
                            : () => widget.onTap!(row),
                        trailing: widget.onTap == null
                            ? null
                            : const Icon(Icons.chevron_right),
                      );
                    },
                  ),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                tooltip: areaText(context, 'previousPage'),
                onPressed: offset == 0
                    ? null
                    : () => reload((offset - data.limit).clamp(0, offset)),
                icon: const Icon(Icons.chevron_left),
              ),
              Text('${data.offset} / ${data.total ?? '…'}'),
              IconButton(
                tooltip: areaText(context, 'nextPage'),
                onPressed: !data.hasMore
                    ? null
                    : () => reload(offset + data.limit),
                icon: const Icon(Icons.chevron_right),
              ),
              IconButton(
                tooltip: areaText(context, 'refresh'),
                onPressed: reload,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
        ],
      );
    },
  );
}
