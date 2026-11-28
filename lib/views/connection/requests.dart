import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/features.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'http_capture.dart';
import 'requests_connections.dart';
import 'requests_detail_pane.dart';
import 'requests_dns.dart';

export 'requests_detail_pane.dart' show RequestsSegment;

/// Every connection of this run, open or closed, newest first, and in a
/// segment of their own the DNS queries. The log the Core's events keep is
/// shown as it changes; polling the open connections adds their speeds and
/// settles what the events missed.
class RequestsView extends ConsumerStatefulWidget {
  final ScrollController? scrollController;
  final RequestsSegment segment;
  final ConnectionStatus status;
  final Future<List<TrackerInfo>> Function()? connectionsReader;
  final MitmQuery? httpQuery;

  const RequestsView({
    super.key,
    this.scrollController,
    this.segment = RequestsSegment.connections,
    this.status = ConnectionStatus.all,
    @visibleForTesting this.connectionsReader,
    @visibleForTesting this.httpQuery,
  });

  @override
  ConsumerState<RequestsView> createState() => _RequestsViewState();
}

class _RequestsViewState extends ConsumerState<RequestsView>
    with
        WidgetsBindingObserver,
        ActivePollingMixin<RequestsView>,
        RouteMotionHoldMixin<RequestsView>,
        ConnectionCountersMixin<RequestsView> {
  late final ConnectionsSegmentController _connections;
  late final DnsSegmentController _dns;
  late final HttpSegmentController _http;
  ProviderSubscription<bool>? _httpVisibilitySubscription;

  var _query = '';
  late var _segment = widget.segment;

  /// Each segment shown so far, kept as it was left while another shows.
  final _bodies = <RequestsSegment, Widget>{};
  final _kept = <RequestsSegment, Offstage>{};
  final _scrollControllers = <RequestsSegment, ScrollController>{};

  BuildContext? _sheet;

  /// Whether the detail stands beside the list rather than in a sheet.
  var _split = false;

  @override
  void initState() {
    super.initState();
    if (_segment == RequestsSegment.http &&
        !_showsHttp(ref.read(patchClashConfigProvider))) {
      _segment = RequestsSegment.connections;
    }
    _connections = ConnectionsSegmentController(
      ref: ref,
      initialStatus: widget.status,
      connectionsReader: widget.connectionsReader,
      isMounted: () => mounted,
      isShowing: () => _segment == RequestsSegment.connections,
      updateWhenRouteSettled: updateWhenRouteSettled,
      onSelectionGone: _closeSheet,
    );
    _dns = DnsSegmentController(
      ref: ref,
      isMounted: () => mounted,
      isShowing: () => _segment == RequestsSegment.dns,
      updateWhenRouteSettled: updateWhenRouteSettled,
    );
    _http = HttpSegmentController(
      ref: ref,
      httpQuery: widget.httpQuery,
      isMounted: () => mounted,
    );
    _httpVisibilitySubscription = ref.listenManual(
      patchClashConfigProvider.select(_showsHttp),
      (_, shows) {
        if (!shows && _segment == RequestsSegment.http) {
          _setSegment(RequestsSegment.connections);
        }
      },
    );
  }

  @override
  void dispose() {
    _httpVisibilitySubscription?.close();
    _httpVisibilitySubscription = null;
    for (final controller in _scrollControllers.values) {
      if (controller != widget.scrollController) {
        controller.dispose();
      }
    }
    _connections.dispose();
    _dns.dispose();
    _http.dispose();
    super.dispose();
  }

  @override
  bool get showsConnectionTraffic => _segment == RequestsSegment.connections;

  @override
  Duration get pollInterval => const Duration(seconds: 1);

  @override
  Future<void> poll(PollGuard isCurrent) async {
    await Future.wait([
      _connections.poll(),
      if (_segment == RequestsSegment.http) _http.poll(),
    ]);
  }

  void _setSegment(RequestsSegment segment) {
    if (segment == _segment) {
      return;
    }
    setState(() => _segment = segment);
    syncConnectionCounters();
    _searchShown();
    switch (segment) {
      case RequestsSegment.connections:
        _connections.catchUpIfBehind();
      case RequestsSegment.dns:
        _dns.catchUpIfBehind();
      case RequestsSegment.http:
        unawaited(_http.poll());
    }
  }

  void _openConnection(TrackerInfo trackerInfo) {
    _setSegment(RequestsSegment.connections);
    _connections.selectId(trackerInfo.id);
  }

  void _search(String query) {
    _query = query;
    _searchShown();
  }

  /// A hidden segment takes the search when shown.
  void _searchShown() {
    switch (_segment) {
      case RequestsSegment.connections:
        _connections.search(_query);
      case RequestsSegment.dns:
        _dns.search(_query);
      case RequestsSegment.http:
        _http.search(_query);
    }
  }

  void _selectDns(DnsQuery dnsQuery) {
    if (ViewScope.isMobileOf(context, listen: false)) {
      showDnsQueryDetail(context, dnsQuery);
      return;
    }
    if (_dns.select(dnsQuery, split: _split)) {
      _showSelected();
    }
  }

  void _selectHttp(MitmExchangeSummary exchange) {
    if (ViewScope.isMobileOf(context, listen: false)) {
      showNestedSheet<void>(
        context,
        builder: (_) =>
            MitmExchangeView(id: exchange.id, showsConnection: true),
      );
      return;
    }
    if (_http.select(exchange, split: _split)) {
      _showSelected();
    }
  }

  void _showSelected() {
    if (!_split && _sheet == null) {
      _openSheet();
    }
  }

  void _select(TrackerInfo trackerInfo) {
    if (_connections.select(trackerInfo, split: _split)) {
      _showSelected();
    }
  }

  /// The selection of the segment shown, which closing the sheet drops.
  Future<void> _openSheet() async {
    final segment = _segment;
    final dnsQuery = _dns.selected.value;
    final httpId = _http.selected.value;
    await showNestedSheet<void>(
      context,
      builder: (context) {
        _sheet = context;
        return switch (segment) {
          RequestsSegment.connections => TrackerMenuScope(
            actions: _connections.menuActions,
            child: TrackerClock(
              child: TrackerInfoDetailSheet(
                selected: _connections.selected,
                rows: _connections.rows,
                title: connectionDetailTitle(context),
              ),
            ),
          ),
          RequestsSegment.dns => DnsQueryDetailSheet(dnsQuery: dnsQuery!),
          RequestsSegment.http => MitmExchangeView(
            id: httpId!,
            showsConnection: true,
          ),
        };
      },
    );
    _sheet = null;
    if (mounted && !_split) {
      _dropSelectionsBut(null);
    }
  }

  void _dropSelectionsBut(RequestsSegment? kept) {
    if (kept != RequestsSegment.connections) {
      _connections.clearSelection();
    }
    if (kept != RequestsSegment.dns) {
      _dns.clearSelection();
    }
    if (kept != RequestsSegment.http) {
      _http.clearSelection();
    }
  }

  bool get _hasSelection => switch (_segment) {
    RequestsSegment.connections => _connections.selected.value != null,
    RequestsSegment.dns => _dns.selected.value != null,
    RequestsSegment.http => _http.selected.value != null,
  };

  void _closeSheet() {
    final sheet = _sheet;
    if (sheet != null && sheet.mounted) {
      SheetProvider.of(sheet)?.nestedNavigatorPop?.call();
    }
  }

  List<PopupMenuItem> _buildMenuItems({
    required bool hasActive,
    required bool offersCapture,
  }) {
    final appLocalizations = context.appLocalizations;
    final section = offersCapture ? const PopupMenuSection() : null;
    return [
      if (offersCapture)
        ...httpCaptureMenuItems(
          ref,
          appLocalizations,
          mitm: ref.watch(
            patchClashConfigProvider.select((state) => state.mitm),
          ),
          isAndroid: system.isAndroid,
        ),
      ...switch (_segment) {
        RequestsSegment.connections => [
          PopupMenuItem(
            label: appLocalizations.closeActiveConnections,
            danger: true,
            section: section,
            onPressed: hasActive
                ? () => _connections.closeActiveConnections(
                    context.appLocalizations,
                  )
                : null,
          ),
        ],
        RequestsSegment.http => const <PopupMenuItem>[],
        RequestsSegment.dns => [
          PopupMenuItem(
            label: appLocalizations.clearDnsCache,
            section: section,
            onPressed: () => _dns.clearCache(context.appLocalizations),
          ),
        ],
      },
    ];
  }

  @override
  Widget build(BuildContext context) {
    final hasActive = ref.watch(
      requestsProvider.select((log) => log.activeCount > 0),
    );
    final showsHttp = ref.watch(patchClashConfigProvider.select(_showsHttp));
    final offersCapture = ref.watch(
      patchClashConfigProvider.select(_offersCapture),
    );
    final body = Stack(
      fit: StackFit.passthrough,
      children: [
        for (final segment in RequestsSegment.values)
          if (segment == _segment || _bodies.containsKey(segment))
            _keptSegment(segment),
      ],
    );
    final mobile = ViewScope.isMobileOf(context);
    return TrackerMenuScope(
      actions: _connections.menuActions,
      child: TrackerClock(
        child: WidthBuilder(
          builder: (context, width) {
            final split = !mobile && width >= _splitMinWidth;
            if (split != _split) {
              _split = split;
              WidgetsBinding.instance.addPostFrameCallback(
                (_) => _settleDetail(),
              );
            }
            return _buildPage(
              body,
              split: split,
              hasActive: hasActive,
              showsHttp: showsHttp,
              offersCapture: offersCapture,
            );
          },
        ),
      ),
    );
  }

  /// A hidden segment's list keeps its place and does no work: its clock
  /// stops and the changes it misses wait for it to show.
  Widget _keptSegment(RequestsSegment segment) {
    final shown = segment == _segment;
    if (_kept[segment] case final kept? when kept.offstage != shown) {
      return kept;
    }
    return _kept[segment] = Offstage(
      key: ValueKey(segment),
      offstage: !shown,
      child: ExcludeFocus(
        excluding: !shown,
        child: TickerMode(
          enabled: shown,
          child: _bodies[segment] ??= _buildSegment(segment),
        ),
      ),
    );
  }

  Widget _buildSegment(RequestsSegment segment) {
    final scrollController = _scrollControllers[segment] =
        segment == widget.segment
        ? widget.scrollController ?? sheetScrollController(context)
        : sheetScrollController(context);
    return switch (segment) {
      RequestsSegment.connections => ConnectionsSegmentList(
        controller: _connections,
        scrollController: scrollController,
      ),
      RequestsSegment.http => HttpSegmentList(
        controller: _http,
        scrollController: scrollController,
        onSelect: _selectHttp,
      ),
      RequestsSegment.dns => DnsQueryList(
        feed: _dns.feed,
        filters: _dns.filters,
        scrollController: scrollController,
        selected: _dns.selected,
        onSelect: _selectDns,
        onFollow: _dns.follow,
      ),
    };
  }

  /// The selection moves between the sheet and the pane as the page's width
  /// crosses where the pane fits.
  void _settleDetail() {
    if (!mounted) {
      return;
    }
    if (_split) {
      _closeSheet();
      return;
    }
    _dropSelectionsBut(_segment);
    if (_hasSelection && _sheet == null) {
      _openSheet();
    }
  }

  Widget _buildPage(
    Widget body, {
    required bool split,
    required bool hasActive,
    required bool showsHttp,
    required bool offersCapture,
  }) {
    final mobile = ViewScope.isMobileOf(context);
    final list = mobile
        ? body
        : TrackerSelection(
            selected: _connections.selected,
            onSelect: _select,
            child: body,
          );
    final header = _buildHeader(showsHttp: showsHttp);
    return Scaffold(
      title: PageLabel.requests.label,
      searchState: AppBarSearchState(onSearch: _search),
      header: split ? null : header,
      menuItems: _buildMenuItems(
        hasActive: hasActive,
        offersCapture: offersCapture,
      ),
      body: split ? _buildSplit(header, list) : list,
    );
  }

  /// The bar spans both panes; the list keeps its header to itself, and the
  /// pane beside it starts level with the header.
  Widget _buildSplit(Widget header, Widget list) {
    return Builder(
      builder: (context) {
        final barInset = MediaQuery.paddingOf(context).top;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: _listWidth,
              child: Padding(
                padding: EdgeInsets.only(top: barInset),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    header,
                    Expanded(
                      child: MediaQuery.removePadding(
                        context: context,
                        removeTop: true,
                        child: FloatingBarScope(
                          inset: 0,
                          child: TopInsetScope(inset: 0, child: list),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: RequestsDetailPane(
                segment: _segment,
                selected: _connections.selected,
                rows: _connections.rows,
                dnsSelected: _dns.selected,
                httpSelected: _http.selected,
                detailTitle: connectionDetailTitle(context),
                top: _headerTop,
                onOpenConnection: _openConnection,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildHeader({required bool showsHttp}) {
    return Padding(
      padding: const EdgeInsets.only(top: _headerTop, bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          Padding(
            padding: EdgeInsets.symmetric(
              horizontal: context.listInsets.margin,
            ),
            child: ConnectedButtonBar<RequestsSegment>(
              segments: [
                (
                  RequestsSegment.connections,
                  context.appLocalizations.connections,
                ),
                if (showsHttp) (RequestsSegment.http, 'HTTP'),
                (RequestsSegment.dns, 'DNS'),
              ],
              value: _segment,
              onChanged: _setSegment,
            ),
          ),
          switch (_segment) {
            RequestsSegment.connections => ConditionFilterRow(
              controller: _connections.filters,
            ),
            RequestsSegment.http => ConditionFilterRow(
              controller: _http.filters,
            ),
            RequestsSegment.dns => ConditionFilterRow(controller: _dns.filters),
          },
        ],
      ),
    );
  }
}

bool _showsHttp(PatchClashConfig state) => httpCapturing(state);

bool _offersCapture(PatchClashConfig state) => state.mitm.enable;

const _listWidth = 392.0;
const _headerTop = 4.0;
final _splitMinWidth = _listWidth + RequestsDetailPane.minWidth;
