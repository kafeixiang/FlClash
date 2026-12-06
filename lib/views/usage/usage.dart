import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/features/usage/usage_period.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/usage.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'usage_detail.dart';
import 'usage_summary.dart';

class UsageView extends ConsumerStatefulWidget {
  const UsageView({super.key});

  @override
  ConsumerState<UsageView> createState() => _UsageViewState();
}

class _UsageViewState extends ConsumerState<UsageView>
    with WidgetsBindingObserver, ActivePollingMixin<UsageView> {
  static const _columnsFrom = 840.0;

  late final ScrollController _controller;
  var _period = UsagePeriod.day;
  var _offset = 0;
  var _today = _currentDay();
  int? _selected;

  static DateTime _currentDay() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  @override
  Duration get pollInterval => const Duration(seconds: 1);

  @override
  Future<void> poll(PollGuard isCurrent) async {
    if (_currentDay() != _today) {
      setState(() {
        _today = _currentDay();
        _selected = null;
      });
    }
    await ref.read(usageActionProvider.notifier).collect();
  }

  @override
  void initState() {
    super.initState();
    // No design library is imported to load these.
    unawaited(initializeDateFormatting());
    _controller = sheetScrollController(context);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _show(UsagePeriod period, int offset) {
    setState(() {
      _period = period;
      _offset = offset;
      _selected = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final range = UsageRange(_period, _offset, _today);
    final bars = ref.watch(usageBarsProvider(range)).value;
    // An hour has only its total stored, so the rankings stay on its day.
    final hour = _period == UsagePeriod.day && _selected != null;
    final day = _period == UsagePeriod.day || _selected == null
        ? null
        : usageDay(range.dateOfBar(_selected!));
    final from = day ?? range.from;
    final to = day ?? range.to;
    final note = hour ? l.usageAllDay(usageRangeTitle(context, range)) : null;
    final scope =
        note ??
        (day == null
            ? usageRangeTitle(context, range)
            : usageBarName(context, range, _selected!));
    final sections = [
      for (final dimension in [
        UsageDimension.app,
        UsageDimension.domain,
        UsageDimension.node,
      ])
        _Ranking(
          dimension: dimension,
          note: note,
          scope: scope,
          from: from,
          to: to,
        ),
    ];
    return Scaffold(
      title: l.trafficUsage,
      isLoading: bars == null,
      body: bars == null
          ? const SizedBox.expand()
          : LayoutBuilder(
              builder: (context, constraints) {
                final items = [
                  ConnectedButtonBar<UsagePeriod>(
                    segments: [
                      (UsagePeriod.day, l.usageDay),
                      (UsagePeriod.week, l.usageWeek),
                      (UsagePeriod.month, l.usageMonth),
                    ],
                    value: _period,
                    onChanged: (period) => _show(period, 0),
                  ),
                  const SizedBox(height: 12),
                  UsageSummary(
                    range: range,
                    bars: bars,
                    selected: _selected,
                    onSelect: (index) => setState(() => _selected = index),
                    onOlder: () => _show(_period, _offset + 1),
                    onNewer: _offset == 0
                        ? null
                        : () => _show(_period, _offset - 1),
                  ),
                  if (constraints.maxWidth < _columnsFrom)
                    ...sections
                  else
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 16,
                      children: [
                        for (final section in sections)
                          Expanded(child: section),
                      ],
                    ),
                ];
                return PrismListView(
                  controller: _controller,
                  itemCount: items.length,
                  itemBuilder: (_, index) => items[index],
                  padding: context.listInsets.page(
                    top: context.sectionsTopPadding,
                    bottom: 20 + context.bottomInset,
                  ),
                );
              },
            ),
    );
  }
}

class _Ranking extends ConsumerWidget {
  const _Ranking({
    required this.dimension,
    required this.note,
    required this.scope,
    required this.from,
    required this.to,
  });

  final UsageDimension dimension;
  final String? note;
  final String scope;
  final int from;
  final int to;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final rows =
        ref.watch(usageTopProvider(dimension, from, to)).value?.rows ??
        const <UsageRank>[];
    if (rows.isEmpty) {
      return const SizedBox.shrink();
    }
    final largest = usageLargest(rows);
    final title = usageDimensionTitle(context, dimension);
    final note = this.note;
    return generateSection(
      title: note == null ? title : '$title · $note',
      items: [
        for (final row in rows)
          MemoBuilder(
            inputs: [dimension, row, largest, scope, from, to],
            builder: (context) => UsageRankRow(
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
            ),
          ),
      ],
    );
  }
}

int usageLargest(List<UsageRank> rows) => rows.fold(
  1,
  (value, row) => value > row.up + row.down ? value : row.up + row.down,
);

String usageItemName(
  BuildContext context,
  WidgetRef ref,
  UsageDimension dimension,
  String name,
) {
  final l = context.appLocalizations;
  if (name.isEmpty) {
    return dimension == UsageDimension.app ? l.unknown : l.other;
  }
  if (dimension == UsageDimension.node && name == 'DIRECT') {
    return l.direct;
  }
  if (dimension == UsageDimension.app) {
    return ref.watch(appLabelProvider(name)).value ?? name;
  }
  return name;
}

class UsageRankRow extends ConsumerWidget {
  const UsageRankRow({
    super.key,
    required this.dimension,
    required this.rank,
    required this.largest,
    this.onTap,
  });

  final UsageDimension dimension;
  final UsageRank rank;
  final int largest;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final total = rank.up + rank.down;
    final name = usageItemName(context, ref, dimension, rank.name);
    final inset = DashboardColors.of(context).tone2;
    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
      child: Row(
        spacing: 12,
        children: [
          if (dimension != UsageDimension.domain)
            UsageItemMark(dimension: dimension, name: rank.name, shown: name),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 7,
              children: [
                Row(
                  spacing: 12,
                  children: [
                    Expanded(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTextStyle.body.of(context),
                      ),
                    ),
                    Text(
                      dashboardTraffic(total),
                      style: AppTextStyle.subheadline
                          .of(context)
                          .toTabular
                          .copyWith(
                            color: context.colorScheme.onSurfaceVariant,
                          ),
                    ),
                  ],
                ),
                ClipRSuperellipse(
                  borderRadius: AppRadius.full,
                  child: SizedBox(
                    height: 4,
                    child: ColoredBox(
                      color: inset,
                      child: FractionallySizedBox(
                        alignment: AlignmentDirectional.centerStart,
                        widthFactor: (total / largest).clamp(0.02, 1),
                        child: ColoredBox(color: context.colorScheme.primary),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    final onTap = this.onTap;
    if (onTap == null) {
      return row;
    }
    return PressSurface(
      fill: Colors.transparent,
      shape: AppShape.all(AppCorner.md),
      onPressed: onTap,
      child: row,
    );
  }
}

/// An app's icon, or the first letter of what an item is shown as.
class UsageItemMark extends StatelessWidget {
  const UsageItemMark({
    super.key,
    required this.dimension,
    required this.name,
    required this.shown,
  });

  static const _size = 40.0;

  final UsageDimension dimension;
  final String name;
  final String shown;

  @override
  Widget build(BuildContext context) {
    final letter = Container(
      width: _size,
      height: _size,
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: DashboardColors.of(context).tone2,
        shape: AppShape.all(AppCorner.sm),
      ),
      child: Text(
        shown.characters.first.toUpperCase(),
        style: AppTextStyle.subheadline.of(context, emphasized: true),
      ),
    );
    if (dimension != UsageDimension.app) {
      return letter;
    }
    return OwnPackageIcon(
      packageName: name,
      size: _size,
      builder: (_, icon) => icon ?? letter,
    );
  }
}
