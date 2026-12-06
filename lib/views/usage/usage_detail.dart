import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/providers/usage.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'usage.dart';

void showUsageDetail(
  BuildContext context, {
  required UsageDimension dimension,
  required String name,
  required String scope,
  required int from,
  required int to,
}) {
  showNestedSheet<void>(
    context,
    builder: (_) => UsageDetailSheet(
      dimension: dimension,
      name: name,
      scope: scope,
      from: from,
      to: to,
    ),
  );
}

String usageDimensionTitle(BuildContext context, UsageDimension dimension) {
  final l = context.appLocalizations;
  return switch (dimension) {
    UsageDimension.app => l.usageApps,
    UsageDimension.domain || UsageDimension.host => l.usageDomains,
    UsageDimension.node => l.usageNodes,
  };
}

class UsageDetailSheet extends ConsumerWidget {
  const UsageDetailSheet({
    super.key,
    required this.dimension,
    required this.name,
    required this.scope,
    required this.from,
    required this.to,
  });

  final UsageDimension dimension;
  final String name;
  final String scope;
  final int from;
  final int to;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(usageDetailProvider(dimension, name, from, to));
    final detail = state.value;
    final error = detail == null ? state.error : null;
    return DetailSheet(
      title: usageItemName(context, ref, dimension, name),
      child: NullStatusSwitcher(
        isLoading: detail == null && error == null,
        child: error != null
            ? NullStatus(
                label: context.appLocalizations.error,
                description: '$error',
                illustration: NullStatusIllustration.error,
              )
            : detail == null
            ? const SizedBox.shrink()
            : Builder(
                builder: (context) {
                  final content = SliverPadding(
                    padding: context.listInsets.page(
                      top: context.contentTopPadding,
                      bottom: 16 + context.bottomInset,
                    ),
                    sliver: SliverMainAxisGroup(
                      slivers: [
                        SliverToBoxAdapter(
                          child: _Head(
                            dimension: dimension,
                            name: name,
                            scope: scope,
                            sum: detail.sum,
                          ),
                        ),
                        NextFrame.sliver(
                          child: SliverMainAxisGroup(
                            slivers: [
                              for (final (other, rows) in detail.parts)
                                _part(context, other, rows),
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                  return ArrivalCacheExtentBuilder(
                    builder: (cacheExtent) => CustomScrollView(
                      scrollCacheExtent: cacheExtent,
                      slivers: [content],
                    ),
                  );
                },
              ),
      ),
    );
  }
}

Widget _part(
  BuildContext context,
  UsageDimension dimension,
  List<UsageRank> rows,
) {
  final largest = usageLargest(rows);
  return generateSliverSection(
    title: usageDimensionTitle(context, dimension),
    items: rows,
    itemBuilder: (row) => MemoBuilder(
      inputs: [dimension, row, largest],
      builder: (_) =>
          UsageRankRow(dimension: dimension, rank: row, largest: largest),
    ),
  );
}

class _Head extends ConsumerWidget {
  const _Head({
    required this.dimension,
    required this.name,
    required this.scope,
    required this.sum,
  });

  final UsageDimension dimension;
  final String name;
  final String scope;
  final UsageSum sum;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.appLocalizations;
    final colors = DashboardColors.of(context);
    final secondary = AppTextStyle.footnote
        .of(context)
        .toTabular
        .copyWith(color: context.colorScheme.onSurfaceVariant);
    final parts = [
      (
        label: l.usageProxy,
        value: sum.proxy,
        color: context.colorScheme.primary,
      ),
      (label: l.direct, value: sum.direct, color: colors.series2),
    ];
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
      decoration: ShapeDecoration(
        color: colors.card,
        shape: AppShape.all(AppCorner.xl),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            spacing: 14,
            children: [
              if (dimension != UsageDimension.domain)
                UsageItemMark(
                  dimension: dimension,
                  name: name,
                  shown: usageItemName(context, ref, dimension, name),
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      scope,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: secondary,
                    ),
                    Text(
                      dashboardTraffic(sum.total),
                      style: DashboardText.figure(
                        context,
                        AppTextStyle.largeTitle,
                      ),
                    ),
                    Text(
                      '↓ ${dashboardTraffic(sum.down)}   '
                      '↑ ${dashboardTraffic(sum.up)}',
                      style: secondary,
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          ProportionBar(
            segments: [
              for (final part in parts) (value: part.value, color: part.color),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 16,
            runSpacing: 4,
            children: [
              for (final part in parts)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6,
                  children: [
                    DecoratedBox(
                      decoration: ShapeDecoration(
                        color: part.color,
                        shape: AppShape.circle,
                      ),
                      child: const SizedBox.square(dimension: 8),
                    ),
                    Text(part.label, style: DashboardText.label(context)),
                    Text(dashboardTraffic(part.value), style: secondary),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }
}
