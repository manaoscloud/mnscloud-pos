import 'package:flutter/material.dart';

import '../ui/strings.dart';
import 'seller_area_api.dart';

class SellerPaging extends StatelessWidget {
  const SellerPaging({
    super.key,
    required this.page,
    required this.onPage,
    this.offset,
    this.busy = false,
    this.showPosition = false,
    this.onRefresh,
  });
  final SellerPage page;
  final ValueChanged<int> onPage;
  final int? offset;
  final bool busy, showPosition;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final current = offset ?? page.offset;
    final s = S.of(context);
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        IconButton(
          tooltip: s.t('previousPage'),
          onPressed: busy || current == 0
              ? null
              : () => onPage((current - page.limit).clamp(0, current)),
          icon: const Icon(Icons.chevron_left),
        ),
        if (showPosition) Text('${page.offset} / ${page.total ?? '…'}'),
        IconButton(
          tooltip: s.t('nextPage'),
          onPressed: busy || !page.hasMore
              ? null
              : () => onPage(current + page.limit),
          icon: const Icon(Icons.chevron_right),
        ),
        if (onRefresh != null)
          IconButton(
            tooltip: s.t('refresh'),
            onPressed: onRefresh,
            icon: const Icon(Icons.refresh),
          ),
      ],
    );
  }
}
