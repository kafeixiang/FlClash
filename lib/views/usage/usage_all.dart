import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/providers/usage.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'usage.dart';
import 'usage_detail.dart';

class UsageAllView extends ConsumerStatefulWidget {
  const UsageAllView({
    super.key,
    required this.dimension,
    required this.scope,
    required this.from,
    required this.to,
  });

  final UsageDimension dimension;
  final String scope;
  final int from;
  final int to;

  @override
  ConsumerState<UsageAllView> createState() => _UsageAllViewState();
}

class _UsageAllViewState extends ConsumerState<UsageAllView> {
  static const _searchDelay = Duration(milliseconds: 250);

  var _query = '';
  Timer? _searching;
  UsageAll? _shown;

  void _onSearch(String query) {
    _searching?.cancel();
    _searching = Timer(_searchDelay, () => setState(() => _query = query));
  }

  @override
  void dispose() {
    _searching?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(
      usageAllProvider(widget.dimension, widget.from, widget.to, _query),
    );
    final error = state.error;
    // A new query's first read keeps the last list up until it lands.
    final all = _shown = error == null ? state.value ?? _shown : null;
    return Scaffold(
      title:
          '${usageDimensionTitle(context, widget.dimension)} · '
          '${widget.scope}',
      searchState: AppBarSearchState(onSearch: _onSearch),
      body: NullStatusSwitcher(
        isLoading: all == null && error == null,
        isEmpty: all != null && all.rows.isEmpty,
        isSearching: _query.isNotEmpty,
        nullStatus: NullStatus(
          label: context.appLocalizations.noData,
          illustration: NullStatusIllustration.data,
        ),
        child: error != null
            ? NullStatus(
                label: context.appLocalizations.error,
                description: '$error',
                illustration: NullStatusIllustration.error,
              )
            : all == null
            ? const SizedBox.shrink()
            : _List(
                dimension: widget.dimension,
                scope: widget.scope,
                from: widget.from,
                to: widget.to,
                all: all,
              ),
      ),
    );
  }
}

class _List extends StatelessWidget {
  const _List({
    required this.dimension,
    required this.scope,
    required this.from,
    required this.to,
    required this.all,
  });

  final UsageDimension dimension;
  final String scope;
  final int from;
  final int to;
  final UsageAll all;

  @override
  Widget build(BuildContext context) {
    final rows = all.rows;
    final largest = usageLargest(rows);
    final content = SliverPadding(
      padding: context.listInsets.page(
        top: context.contentTopPadding,
        bottom: 20 + context.bottomInset,
      ),
      sliver: SliverMainAxisGroup(
        slivers: [
          SliverPrismList(
            itemCount: rows.length,
            itemBuilder: (context, index) {
              final row = rows[index];
              return UsageRankRow(
                key: ValueKey(row.name),
                dimension: dimension,
                rank: row,
                largest: largest,
                onTap: () => showUsageDetail(
                  context,
                  dimension: dimension,
                  name: row.name,
                  scope: scope,
                  from: from,
                  to: to,
                ),
              );
            },
          ),
          if (all.more)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: Text(
                  context.appLocalizations.usageLargestShown(usageAllLimit),
                  textAlign: TextAlign.center,
                  style: AppTextStyle.footnote
                      .of(context)
                      .copyWith(color: context.colorScheme.onSurfaceVariant),
                ),
              ),
            ),
        ],
      ),
    );
    return CustomScrollView(slivers: [content]);
  }
}
