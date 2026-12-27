part of 'memory_info.dart';

class MemoryDetailSheet extends ConsumerStatefulWidget {
  const MemoryDetailSheet({
    super.key,
    required this.coreInProcess,
    @visibleForTesting this.memoryReader,
  });

  final bool coreInProcess;
  final MemoryReader? memoryReader;

  @override
  ConsumerState<MemoryDetailSheet> createState() => _MemoryDetailSheetState();
}

class _MemoryDetailSheetState extends ConsumerState<MemoryDetailSheet>
    with
        WidgetsBindingObserver,
        ActivePollingMixin<MemoryDetailSheet>,
        _MemoryPolling<MemoryDetailSheet>,
        RouteMotionHoldMixin<MemoryDetailSheet> {
  static const _minReleaseFeedback = Duration(milliseconds: 500);

  Future<int?>? _release;
  bool _stale = false;
  bool _expanded = false;

  @override
  void invalidateSample() {
    if (_stale) setState(() => _stale = false);
  }

  @override
  Future<void> poll(PollGuard isCurrent) async {
    var released = false;
    final release = _release;
    if (release != null) {
      final session = await release;
      if (!isCurrent()) {
        return;
      }
      released = session == ref.read(endedCoreSessionsProvider);
      setState(() => _release = null);
    }
    final before = released ? history.baseline : null;
    final reading = await readMemory(
      isCurrent,
      widget.memoryReader,
      coreInProcess: widget.coreInProcess,
      view: StatsView.detail,
    );
    if (!isCurrent()) {
      return;
    }
    updateWhenRouteSettled(() {
      if (!isCurrent()) {
        return;
      }
      if (reading == null) {
        if (!_stale) {
          setState(() => _stale = true);
        }
        return;
      }
      history.publish(reading);
      if (_stale) setState(() => _stale = false);
      if (released) {
        final memory = reading.sample;
        final comparable =
            before != null &&
            (widget.coreInProcess ||
                (before.coreTotal == null) == (memory.coreTotal == null));
        final drop = comparable ? before.total - memory.total : 0;
        final l = context.appLocalizations;
        dialogs.showBanner(
          drop > 0 ? l.memoryReleasedSize(drop.traffic.show) : l.memoryReleased,
          level: BannerLevel.success,
        );
      }
    });
  }

  void _handleRelease() {
    if (_release != null || !canPoll) {
      return;
    }
    setState(() {
      _release = _requestRelease();
    });
    restartPolling();
  }

  Future<int?> _requestRelease() async {
    final session = ref.read(endedCoreSessionsProvider);
    final failure = context.appLocalizations.releaseMemoryFailed;
    try {
      await (
        ref.read(coreHandlerProvider).api.releaseMemory(),
        Future<void>.delayed(_minReleaseFeedback),
      ).wait;
      return session;
    } catch (error) {
      commonPrint.log(
        'releaseMemory error: $error',
        logLevel: coreFailureLogLevel(error),
      );
      if (canPoll && ref.read(endedCoreSessionsProvider) == session) {
        dialogs.showBanner(failure, level: BannerLevel.error);
      }
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final (snapshot, diagnostics) = ref.watch(
      _historyProvider.select((view) => (view.current, view.diagnostics)),
    );
    final status = ref.watch(coreStatusProvider);
    return Scaffold(
      title: appLocalizations.memoryInfo,
      actions: [
        AppBarActionButton(
          data: IconButtonData(
            glyph: AppGlyphs.broom,
            tooltip: appLocalizations.releaseMemory,
            isLoading: _release != null,
            onPressed: _handleRelease,
          ),
        ),
      ],
      body: ListView(
        padding: context.listInsets.page().copyWith(
          top: context.contentTopPadding,
          bottom: 20 + context.bottomInset,
        ),
        children: [
          _MemoryOverview(
            bytes: snapshot?.total,
            parts: widget.coreInProcess
                ? null
                : _memoryParts(context, snapshot, status),
          ),
          ...switch (status) {
            CoreStatus.connected =>
              _MemoryRows(context, ref, diagnostics).build(
                expanded: _expanded,
                toggle: () => setState(() => _expanded = !_expanded),
              ),
            CoreStatus.connecting => [
              generateGroup([
                ListItem(title: Text(appLocalizations.coreStarting)),
              ]),
            ],
            CoreStatus.disconnected => [
              generateGroup([
                ListItem(title: Text(appLocalizations.memoryCoreNotRunning)),
              ]),
            ],
          },
          if (_stale)
            ListFooter(
              text: snapshot == null
                  ? appLocalizations.updateFailed
                  : appLocalizations.memoryStale,
            ),
        ],
      ),
    );
  }
}

class _MemoryOverview extends StatelessWidget {
  const _MemoryOverview({required this.bytes, required this.parts});

  final int? bytes;
  final List<_MemoryPart>? parts;

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final colorScheme = context.colorScheme;
    final total = bytes?.traffic;
    final desktop = DashboardDensity.of(MediaQuery.sizeOf(context)).isDesktop;
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: context.listInsets.leading,
      ).copyWith(top: infoSectionContentGap),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            appLocalizations.total,
            style: AppTextStyle.headline
                .of(context)
                .copyWith(color: colorScheme.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                total?.value ?? _pendingValue,
                style: AppTextStyle.title1
                    .of(context, emphasized: true)
                    .copyWith(color: colorScheme.onSurface),
              ),
              if (total != null) ...[
                const SizedBox(width: 6),
                Text(
                  total.unit,
                  style: AppTextStyle.headline
                      .of(context)
                      .copyWith(color: colorScheme.onSurfaceVariant),
                ),
              ],
            ],
          ),
          SizedBox(
            height: desktop ? 132 : 108,
            child: _MemoryGraph(desktop: desktop),
          ),
          if (parts case final parts?) ...[
            const SizedBox(height: 16),
            _memoryBar(parts),
            const SizedBox(height: infoSectionContentGap),
            Text(
              appLocalizations.memoryEstimateDesc,
              style: AppTextStyle.footnote
                  .of(context)
                  .copyWith(color: colorScheme.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );
  }
}

const _pendingValue = '—';

String? _size(int? bytes) {
  if (bytes == null) {
    return null;
  }
  final value = bytes.traffic;
  return '${value.value} ${value.unit}';
}

class _MemoryRows {
  _MemoryRows(BuildContext context, WidgetRef ref, _Diagnostics? diagnostics)
    : _l = context.appLocalizations,
      _style = DashboardText.figure(context, AppTextStyle.subheadline),
      _stats = diagnostics?.stats;

  final AppLocalizations _l;
  final TextStyle _style;
  final CoreMemoryStats? _stats;

  Widget _row(String name, String value, [Glyph? icon]) => ListItem(
    leading: icon == null ? null : GlyphIcon(icon),
    title: Text(name),
    trailing: DefaultTextStyle(
      style: _style,
      textAlign: TextAlign.end,
      child: Text(value),
    ),
  );

  List<Widget> build({required bool expanded, required VoidCallback toggle}) {
    final stats = _stats;
    final l = _l;
    final items = <Widget>[
      _row(
        l.memoryCoreHeapInuse,
        stats == null ? _pendingValue : _size(stats.heapInuse)!,
        AppGlyphs.memory,
      ),
      _row(
        l.memoryCoreHeapIdle,
        stats == null ? _pendingValue : _size(stats.heapIdle)!,
        AppGlyphs.layers,
      ),
      _row(
        l.memoryCoreStack,
        stats == null ? _pendingValue : _size(stats.stackInuse)!,
        AppGlyphs.code,
      ),
      _row(
        l.memoryCoreRuntime,
        stats == null ? _pendingValue : _size(stats.runtimeOther)!,
        AppGlyphs.cpu,
      ),
    ];
    return [const SizedBox(height: listSectionGap), generateGroup(items)];
  }
}
