import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/features.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/views/connection/connection_poller.dart';
import 'package:fl_clash/views/connection/requests.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'card.dart';
import 'current_outbound.dart';

part 'connections_table_columns.dart';

/// Enough to fill the tallest card several times over; the full feed is a
/// tap away.
const _maxFeedRows = 100;
const _midTableWidth = 620.0;
const _wideTableWidth = 880.0;
const _cellInset = 8.0;
const _tableGap = 12.0;
const _headerHeight = 32.0;
const _minRows = 3;

double _tabHeightOf(DashboardDensity density) => density.isCompact ? 32 : 36;

double _rowHeightOf(DashboardDensity density) => density.isCompact ? 32 : 34;

/// Keeps the pill tabs concentric with the card's corners.
double _tabInsetOf(DashboardDensity density) =>
    dashboardCardRadius(density) - _tabHeightOf(density) / 2;

double connectionsTableTop(DashboardDensity density, double scale) =>
    _tabInsetOf(density) + _tabHeightOf(density) * scale + _tableGap;

/// The grid gives the tables a row once they can show their head and a few
/// connections; shorter, it shows the summary cards.
double connectionsTableMinHeight(DashboardDensity density, double scale) =>
    connectionsTableTop(density, scale) +
    (_headerHeight + _rowHeightOf(density) * _minRows) * scale;

enum DashboardFeed {
  connections,
  requests,
  dns;

  String get label => switch (this) {
    connections => currentAppLocalizations.liveConnections,
    requests => currentAppLocalizations.recentRequests,
    dns => PageLabel.dns.label,
  };
}

void openDashboardFeed(BuildContext context, DashboardFeed feed) {
  showSnapSheet(
    context,
    builder: (_, controller) => NestedPagedSheet(
      builder: (_) => switch (feed) {
        DashboardFeed.connections => RequestsView(
          scrollController: controller,
          status: ConnectionStatus.active,
        ),
        DashboardFeed.requests => RequestsView(scrollController: controller),
        DashboardFeed.dns => RequestsView(
          scrollController: controller,
          segment: RequestsSegment.dns,
        ),
      },
    ),
  );
}

/// Polls the live connections while the dashboard is shown: the whole list
/// while its table is open, only the count otherwise.
mixin ConnectionsPolling<T extends ConsumerStatefulWidget>
    on
        ConsumerState<T>,
        WidgetsBindingObserver,
        ActivePollingMixin<T>,
        RouteMotionHoldMixin<T> {
  final connectionCount = ValueNotifier(0);
  List<TrackerInfo> connections = const [];
  var tcpCount = 0;
  var udpCount = 0;
  Object? _polledLineage;
  int? _polledRevision;

  bool get pollsConnections;

  @override
  Duration get pollInterval => Duration(seconds: pollsConnections ? 1 : 2);

  void clearConnections() {
    connections = const [];
    tcpCount = 0;
    udpCount = 0;
    _polledLineage = null;
    _polledRevision = null;
  }

  @override
  void dispose() {
    connectionCount.dispose();
    super.dispose();
  }

  @override
  Future<void> poll(PollGuard _) async {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) {
      connectionCount.value = 0;
      _polledLineage = null;
      _polledRevision = null;
      if (connections.isNotEmpty) {
        updateWhenRouteSettled(() => setState(clearConnections));
      }
      return;
    }
    if (pollsConnections) {
      pollConnections(ref);
      final log = ref.read(requestsProvider);
      connectionCount.value = ref.read(connectionBookProvider).count;
      if (identical(log.lineage, _polledLineage) &&
          log.revision == _polledRevision &&
          connections.isEmpty) {
        return;
      }
      _polledLineage = log.lineage;
      _polledRevision = log.revision;
      final snapshot = log.activeSnapshot();
      if (snapshot.active.isEmpty && connections.isEmpty) {
        return;
      }
      updateWhenRouteSettled(
        () => setState(() {
          connections = snapshot.active;
          tcpCount = snapshot.tcpCount;
          udpCount = snapshot.udpCount;
        }),
      );
    } else {
      connectionCount.value = ref.read(connectionBookProvider).count;
    }
  }
}

/// Follows a counter the Core moves per event, at the cadence the feed's own
/// list repaints at.
class ThrottledCount extends ConsumerStatefulWidget {
  const ThrottledCount({
    super.key,
    required this.provider,
    required this.builder,
  });

  final ProviderListenable<int> provider;
  final Widget Function(BuildContext context, int count) builder;

  @override
  ConsumerState<ThrottledCount> createState() => _ThrottledCountState();
}

class _ThrottledCountState extends ConsumerState<ThrottledCount> {
  late var _count = ref.read(widget.provider);
  late var _latest = _count;
  Timer? _repaint;
  var _active = true;

  @override
  void initState() {
    super.initState();
    ref.listenManual(widget.provider, (_, next) {
      _latest = next;
      if (!_active) {
        return;
      }
      _repaint ??= Timer(renderThrottleDuration, _showLatest);
    });
  }

  void _showLatest() {
    _repaint = null;
    setState(() => _count = _latest);
  }

  // A card can stay deactivated across timer ticks; a repaint there throws.
  @override
  void deactivate() {
    _active = false;
    _repaint?.cancel();
    _repaint = null;
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _active = true;
    _count = _latest;
  }

  @override
  void dispose() {
    _repaint?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _count);
}

class ConnectionsTableCard extends ConsumerStatefulWidget {
  const ConnectionsTableCard({super.key});

  @override
  ConsumerState<ConnectionsTableCard> createState() =>
      _ConnectionsTableCardState();
}

class _ConnectionsTableCardState extends ConsumerState<ConnectionsTableCard>
    with
        WidgetsBindingObserver,
        ActivePollingMixin<ConnectionsTableCard>,
        RouteMotionHoldMixin<ConnectionsTableCard>,
        ConnectionsPolling<ConnectionsTableCard>,
        ConnectionCountersMixin<ConnectionsTableCard> {
  var _feed = DashboardFeed.connections;
  List<TrackerInfo> _requests = const [];
  List<DnsQuery> _queries = const [];
  var _requestsSorted = false;
  Timer? _snapshot;

  @override
  bool get pollsConnections => _feed == DashboardFeed.connections;

  @override
  bool get showsConnectionTraffic => _feed != DashboardFeed.dns;

  @override
  void initState() {
    super.initState();
    _takeSnapshot();
    ref.listenManual(
      requestsProvider.select((state) => state.revision),
      (_, _) => _scheduleSnapshot(DashboardFeed.requests),
    );
    ref.listenManual(
      dnsQueriesProvider.select((state) => state.revision),
      (_, _) => _scheduleSnapshot(DashboardFeed.dns),
    );
  }

  @override
  void dispose() {
    _snapshot?.cancel();
    super.dispose();
  }

  void _scheduleSnapshot(DashboardFeed feed) {
    if (feed != _feed) return;
    _snapshot ??= Timer(renderThrottleDuration, () {
      _snapshot = null;
      if (mounted) updateWhenRouteSettled(() => setState(_takeSnapshot));
    });
  }

  void _takeSnapshot() {
    switch (_feed) {
      case DashboardFeed.requests:
        final log = ref.read(requestsProvider);
        _requests = _requestsSorted
            ? log.list.reversed.toList()
            : log.recentReversed(_maxFeedRows);
      case DashboardFeed.dns:
        _queries = ref.read(dnsQueriesProvider).list.reversed.toList();
      case DashboardFeed.connections:
        break;
    }
  }

  void _select(DashboardFeed feed) {
    if (feed == _feed) return;
    setState(() {
      _feed = feed;
      if (feed != DashboardFeed.connections) {
        clearConnections();
      }
      if (feed != DashboardFeed.requests) {
        _requestsSorted = false;
      }
      _takeSnapshot();
    });
    syncConnectionCounters();
    if (feed == DashboardFeed.connections) {
      stopPolling();
      startPolling();
    }
  }

  void _handleRequestsSortChanged(RecordSort? sort) {
    final sorted = sort != null;
    if (_requestsSorted == sorted) {
      return;
    }
    _requestsSorted = sorted;
    setState(_takeSnapshot);
  }

  @override
  Widget build(BuildContext context) {
    final density = DashboardDensityScope.of(context);
    final scale = DashboardDensityScope.scaleOf(context);
    final rowHeight = _rowHeightOf(density) * scale;
    final appLocalizations = context.appLocalizations;
    final headerHeight = _tabHeightOf(density) * scale;
    final tabInset = _tabInsetOf(density);
    final cellStart = dashboardCardPadding(density).left - _cellInset;
    Widget segment(DashboardFeed feed, Widget count) => ConnectedButton(
      selected: _feed == feed,
      first: feed == DashboardFeed.values.first,
      last: feed == DashboardFeed.values.last,
      outer: headerHeight / 2,
      inner: 8,
      background: DashboardColors.of(context).tone,
      semanticLabel: feed.label,
      onTap: () => _select(feed),
      builder: (foreground) => _FeedSegment(
        label: feed.label,
        count: count,
        height: headerHeight,
        foreground: foreground,
      ),
    );
    return DashboardCard(
      semanticLabel: appLocalizations.liveConnections,
      padding: EdgeInsets.fromLTRB(cellStart, tabInset, cellStart, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: headerHeight,
            padding: EdgeInsets.symmetric(horizontal: tabInset - cellStart),
            child: LayoutBuilder(
              builder: (context, constraints) => DashboardCappedRow(
                share: 0.45,
                start: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: AlignmentDirectional.centerStart,
                  child: ConnectedButtonGroup(
                    children: [
                      segment(
                        DashboardFeed.connections,
                        ValueListenableBuilder(
                          valueListenable: connectionCount,
                          builder: (context, count, _) => _TabCount(count),
                        ),
                      ),
                      segment(
                        DashboardFeed.requests,
                        ThrottledCount(
                          provider: requestCountProvider,
                          builder: (_, count) => _TabCount(count),
                        ),
                      ),
                      segment(
                        DashboardFeed.dns,
                        ThrottledCount(
                          provider: dnsQueryCountProvider,
                          builder: (_, count) => _TabCount(count),
                        ),
                      ),
                    ],
                  ),
                ),
                end: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 8,
                  children: [
                    if (_feed == DashboardFeed.connections &&
                        connections.isNotEmpty &&
                        constraints.maxWidth >= _midTableWidth) ...[
                      DashboardChip(
                        label: 'TCP $tcpCount',
                        tone: DashboardChipTone.idle,
                      ),
                      DashboardChip(
                        label: 'UDP $udpCount',
                        tone: DashboardChipTone.idle,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: _tableGap),
          Expanded(
            child: switch (_feed) {
              DashboardFeed.connections => _Table<TrackerInfo>(
                key: const ValueKey(DashboardFeed.connections),
                tableId: 'dashboard.connections',
                items: connections,
                rowHeight: rowHeight,
                columnsOf: (width) => _connectionColumns(context, width),
              ),
              DashboardFeed.requests => _Table<TrackerInfo>(
                key: const ValueKey(DashboardFeed.requests),
                tableId: 'dashboard.requests',
                items: _requests,
                rowHeight: rowHeight,
                columnsOf: (_) => _requestColumns(context),
                onSortChanged: _handleRequestsSortChanged,
              ),
              DashboardFeed.dns => _Table<DnsQuery>(
                key: const ValueKey(DashboardFeed.dns),
                tableId: 'dashboard.dns',
                items: _queries,
                rowHeight: rowHeight,
                columnsOf: (_) => _dnsColumns(context),
              ),
            },
          ),
        ],
      ),
    );
  }
}

class _TabCount extends StatelessWidget {
  const _TabCount(this.count);

  final int count;

  @override
  Widget build(BuildContext context) {
    return Text(
      dashboardCount(count),
      maxLines: 1,
      style: AppTextStyle.subheadline
          .of(context, emphasized: true)
          .toTabular
          .copyWith(color: DefaultTextStyle.of(context).style.color),
    );
  }
}

class _FeedSegment extends StatelessWidget {
  const _FeedSegment({
    required this.label,
    required this.count,
    required this.height,
    required this.foreground,
  });

  final String label;
  final Widget count;
  final double height;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            DefaultTextStyle.merge(
              style: TextStyle(color: foreground),
              child: count,
            ),
            Text(
              label,
              maxLines: 1,
              style: AppTextStyle.footnote
                  .of(context, emphasized: true)
                  .copyWith(color: foreground),
            ),
          ],
        ),
      ),
    );
  }
}

class _Table<T> extends ConsumerStatefulWidget {
  const _Table({
    super.key,
    required this.tableId,
    required this.items,
    required this.rowHeight,
    required this.columnsOf,
    this.onSortChanged,
  });

  final String tableId;
  final List<T> items;
  final double rowHeight;
  final List<RecordColumn<T>> Function(double width) columnsOf;
  final ValueChanged<RecordSort?>? onSortChanged;

  @override
  ConsumerState<_Table<T>> createState() => _TableState<T>();
}

class _TableState<T> extends ConsumerState<_Table<T>>
    with TableColumnWidthsMixin<_Table<T>> {
  final _sorter = RecordSorter<T>();
  RecordSort? _sort;

  @override
  String get tableId => widget.tableId;

  @override
  Widget build(BuildContext context) {
    final rowHeight = widget.rowHeight;
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = widget.columnsOf(constraints.maxWidth);
        final layouts = [for (final column in columns) column.layout];
        final widths = tableColumnWidths(
          layouts,
          constraints.maxWidth,
          columnWidths,
        );
        final sorted = _sorter.sort(widget.items, columns, _sort);
        final items = sorted.length > _maxFeedRows
            ? sorted.sublist(0, _maxFeedRows)
            : sorted;
        final headerHeight =
            _headerHeight * DashboardDensityScope.scaleOf(context);
        final overflows =
            items.length * rowHeight + 2 > constraints.maxHeight - headerHeight;
        final shape = AppShape.all(DashboardCorner.tableHeader);
        final fill = ShapeDecoration(
          color: DashboardColors.of(context).tone,
          shape: shape,
        );
        final body = PrismListView(
          padding: const EdgeInsets.only(top: 2),
          itemExtent: rowHeight,
          itemCount: items.length,
          itemBuilder: (_, index) => MemoBuilder(
            inputs: [
              widget.items,
              context.appLocalizations,
              _sort,
              index,
              rowHeight,
              constraints.maxWidth,
              ...widths,
            ],
            builder: (context) {
              final item = items[index];
              final cells = DefaultTextStyle.merge(
                style: AppTextStyle.footnote.of(context),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                child: TableCells(
                  columns: layouts,
                  widths: widths,
                  height: rowHeight,
                  inset: _cellInset,
                  cells: [
                    for (final column in columns) column.cell(context, item),
                  ],
                ),
              );
              return index.isOdd
                  ? DecoratedBox(decoration: fill, child: cells)
                  : cells;
            },
          ),
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DecoratedBox(
              decoration: fill,
              child: Surface.transparent(
                shape: shape,
                clipBehavior: Clip.antiAlias,
                child: _header(columns, widths, headerHeight),
              ),
            ),
            Expanded(
              child: items.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 24),
                        child: Text(
                          context.appLocalizations.noData,
                          style: DashboardText.label(context),
                        ),
                      ),
                    )
                  : overflows
                  ? DashboardFadeOut(child: body)
                  : body,
            ),
          ],
        );
      },
    );
  }

  Widget _header(List<RecordColumn<T>> columns, List<double> widths, double h) {
    final layouts = [for (final column in columns) column.layout];
    final style = AppTextStyle.caption1
        .of(context, emphasized: true)
        .copyWith(color: context.colorScheme.onSurfaceVariant);
    return TableColumnResizer(
      columns: layouts,
      widths: widths,
      onResize: (boundary, delta) =>
          resizeColumn(layouts, widths, boundary, delta),
      onResizeEnd: saveColumnWidths,
      onReset: resetColumnWidths,
      child: TableCells(
        columns: layouts,
        widths: widths,
        height: h,
        inset: 0,
        cells: [
          for (final column in columns)
            RecordHeaderCell(
              label: column.layout.label,
              end: column.layout.end,
              style: style,
              inset: _cellInset,
              descending: _sort?.columnId == column.id
                  ? _sort?.descending
                  : null,
              onTap: column.sortKey == null
                  ? null
                  : () {
                      final next = nextRecordSort(_sort, column);
                      setState(() => _sort = next);
                      widget.onSortChanged?.call(next);
                    },
            ),
        ],
      ),
    );
  }
}
