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
    final sections = [
      for (final (dimension, title) in [
        (UsageDimension.app, l.usageApps),
        (UsageDimension.domain, l.usageDomains),
        (UsageDimension.node, l.usageNodes),
      ])
        _Ranking(
          dimension: dimension,
          title: title,
          note: note,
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
    required this.title,
    required this.note,
    required this.from,
    required this.to,
  });

  final UsageDimension dimension;
  final String title;
  final String? note;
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
    final largest = rows.fold(
      1,
      (value, row) => value > row.up + row.down ? value : row.up + row.down,
    );
    final note = this.note;
    return generateSection(
      title: note == null ? title : '$title · $note',
      items: [
        for (final row in rows)
          UsageRankRow(dimension: dimension, rank: row, largest: largest),
      ],
    );
  }
}

class UsageRankRow extends ConsumerWidget {
  const UsageRankRow({
    super.key,
    required this.dimension,
    required this.rank,
    required this.largest,
  });

  static const _markSize = 40.0;

  final UsageDimension dimension;
  final UsageRank rank;
  final int largest;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.appLocalizations;
    final total = rank.up + rank.down;
    final label = dimension == UsageDimension.app
        ? ref.watch(appLabelProvider(rank.name)).value
        : null;
    final name = rank.name.isEmpty
        ? (dimension == UsageDimension.app ? l.unknown : l.other)
        : rank.name == 'DIRECT' && dimension == UsageDimension.node
        ? l.direct
        : label ?? rank.name;
    final inset = DashboardColors.of(context).tone2;
    final mark = Container(
      width: _markSize,
      height: _markSize,
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: inset,
        shape: AppShape.all(AppCorner.sm),
      ),
      child: Text(
        name.characters.first.toUpperCase(),
        style: AppTextStyle.subheadline.of(context, emphasized: true),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
      child: Row(
        spacing: 12,
        children: [
          if (dimension == UsageDimension.app)
            OwnPackageIcon(
              packageName: rank.name,
              size: _markSize,
              builder: (_, icon) => icon ?? mark,
            )
          else if (dimension == UsageDimension.node)
            mark,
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
  }
}
