part of '../action.dart';

typedef _UsageBucketKey = ({
  DateTime slot,
  String app,
  String domain,
  String host,
  String node,
  bool direct,
});

class _TrackedUsageConn {
  _TrackedUsageConn({
    required this.app,
    required this.domain,
    required this.host,
    required this.node,
    required this.direct,
    required this.lastUp,
    required this.lastDown,
  });

  final String app;
  final String domain;
  final String host;
  final String node;
  final bool direct;
  int lastUp;
  int lastDown;
}

@Riverpod(keepAlive: true)
class UsageAction extends _$UsageAction {
  final _conns = <int, _TrackedUsageConn>{};
  final _pending = <_UsageBucketKey, ({int up, int down})>{};
  final _writes = SerialTaskScheduler();
  Timer? _flushTimer;

  static const _flushInterval = Duration(seconds: 5);

  @override
  void build() {
    ref.onDispose(() {
      _flushTimer?.cancel();
      _flushTimer = null;
    });
  }

  bool get _recording =>
      ref.read(appSettingProvider.select((state) => state.trafficStatistics));

  void recordOpened(TrackerInfo info) {
    if (!_recording) return;
    final meta = info.metadata;
    final host = meta.host.isNotEmpty ? meta.host : meta.destinationIP;
    final domain = _domainOf(host);
    final node = info.chains.isNotEmpty ? info.chains.first : 'DIRECT';
    final direct = node == 'DIRECT';
    final appName = meta.process.isNotEmpty ? meta.process : '';
    final up = info.upload;
    final down = info.download;
    _conns[info.id] = _TrackedUsageConn(
      app: appName,
      domain: domain,
      host: host,
      node: node,
      direct: direct,
      lastUp: up,
      lastDown: down,
    );
    if (up > 0 || down > 0) {
      _addDelta(_conns[info.id]!, up, down);
    }
  }

  void recordTraffic(Map<int, RequestTraffic> updates) {
    if (!_recording || updates.isEmpty) return;
    for (final entry in updates.entries) {
      final tracked = _conns[entry.key];
      if (tracked == null) continue;
      final up = entry.value.upload;
      final down = entry.value.download;
      final deltaUp = up > tracked.lastUp ? up - tracked.lastUp : 0;
      final deltaDown = down > tracked.lastDown ? down - tracked.lastDown : 0;
      tracked.lastUp = up;
      tracked.lastDown = down;
      if (deltaUp > 0 || deltaDown > 0) {
        _addDelta(tracked, deltaUp, deltaDown);
      }
    }
  }

  void recordClosed(Iterable<int> ids) {
    for (final id in ids) {
      _conns.remove(id);
    }
  }

  void resetTracking() {
    _conns.clear();
  }

  void _addDelta(_TrackedUsageConn tracked, int up, int down) {
    final now = DateTime.now().toUtc();
    final slot = DateTime.utc(now.year, now.month, now.day, now.hour);
    final key = (
      slot: slot,
      app: tracked.app,
      domain: tracked.domain,
      host: tracked.host,
      node: tracked.node,
      direct: tracked.direct,
    );
    final prev = _pending[key];
    _pending[key] = (up: (prev?.up ?? 0) + up, down: (prev?.down ?? 0) + down);
    _flushTimer ??= Timer(_flushInterval, () {
      _flushTimer = null;
      unawaited(collect());
    });
  }

  Future<void> collect() {
    if (_pending.isEmpty) return Future.value();
    final samples = [
      for (final entry in _pending.entries)
        UsageSample(
          slot: entry.key.slot,
          app: entry.key.app,
          domain: entry.key.domain,
          host: entry.key.host,
          node: entry.key.node,
          direct: entry.key.direct,
          up: entry.value.up,
          down: entry.value.down,
        ),
    ];
    _pending.clear();
    final batchId = DateTime.now().microsecondsSinceEpoch;
    return _writes.run(() async {
      try {
        await usageDatabase.ingest(batchId, samples);
      } catch (error) {
        commonPrint.log(
          'usage ingest failed: ${compactError(error)}',
          logLevel: LogLevel.error,
        );
      }
    });
  }

  Future<void> collectLast() => collect();

  Future<void> end() async {
    await collect();
    _conns.clear();
  }

  Future<void> stop() => end();

  Future<void> close() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    _pending.clear();
    _conns.clear();
    await _writes.run(() async {});
  }
}

String _domainOf(String host) {
  final clean = host.trim().toLowerCase();
  if (clean.isEmpty) return '';
  if (InternetAddress.tryParse(clean) != null) return clean;
  final parts = clean.split('.');
  if (parts.length <= 2) return clean;
  return '${parts[parts.length - 2]}.${parts.last}';
}
