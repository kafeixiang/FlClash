part of '../action.dart';

const usageLastTimeout = Duration(seconds: 1);

@Riverpod(keepAlive: true)
class UsageAction extends _$UsageAction {
  Future<void> _queue = Future.value();
  bool _closed = false;

  @override
  void build() {}

  /// One answer holds only part of what the Core has, and a moving connection never empties it.
  Future<void> collect() => _enqueue(_take);

  Future<void> collectLast() =>
      _enqueue(_takeTwice).timeout(usageLastTimeout, onTimeout: () {});

  Future<void> end() => _enqueue(() async {
    try {
      await _collect(live: true);
      await _collect(live: true);
    } finally {
      await _stop();
    }
  });

  Future<void> stop() => _enqueue(_stop);

  Future<void> close() => _queue = _queue.then((_) => _closed = true);

  /// The first may only answer a batch left over from before.
  Future<void> _takeTwice() async {
    await _take();
    await _take();
  }

  Future<void> _enqueue(Future<void> Function() step) {
    return _queue = _queue.then((_) async {
      if (_closed ||
          !ref.mounted ||
          ref.read(coreStatusProvider) != CoreStatus.connected) {
        return;
      }
      try {
        await step();
      } catch (error) {
        commonPrint.log(
          'usage collection failed: ${compactError(error)}',
          logLevel: coreFailureLogLevel(error),
        );
      }
    });
  }

  Future<void> _take() =>
      _collect(live: ref.read(appSettingProvider).trafficStatistics);

  /// The head read waits out a native step begun before the engine attached. The take
  /// opens the Core's recording, but its batch waits until the kept ones are stored:
  /// the database tells a batch from the last stored one only.
  Future<void> _collect({required bool live}) async {
    final first = await service?.headUsage();
    final api = ref.read(coreHandlerProvider).api;
    final batch = live ? await api.takeUsage() : null;
    await _storeKept(first);
    if (batch != null && batch.id != 0) {
      await usageDatabase.ingest(batch.id, _samples(batch));
      await api.ackUsage(batch.id);
    }
  }

  Future<void> _stop() => ref.read(coreHandlerProvider).api.stopUsage();

  Future<void> _storeKept(SpooledUsage? first) async {
    final spool = service;
    if (spool == null) {
      return;
    }
    for (var kept = first; kept != null; kept = await spool.headUsage()) {
      final batch = await _parse(kept);
      if (batch != null) {
        await usageDatabase.ingest(batch.id, batch.samples);
      }
      await spool.dropUsage(kept.file);
    }
  }

  Future<_Kept?> _parse(SpooledUsage kept) async {
    try {
      return kept.batch.length < coreOffloadBytes
          ? _decode(kept.batch)
          : await Isolate.run(() => _decode(kept.batch));
    } catch (error) {
      commonPrint.log(
        'usage batch ${kept.file} dropped: ${compactError(error)}',
        logLevel: LogLevel.error,
      );
      return null;
    }
  }
}

typedef _Kept = ({int id, List<UsageSample> samples});

_Kept _decode(String text) {
  final batch = UsageBatch.fromJson(json.decode(text) as Map<String, Object?>);
  return (id: batch.id, samples: _samples(batch));
}

List<UsageSample> _samples(UsageBatch batch) => [
  for (final entry in batch.entries)
    UsageSample(
      slot: DateTime.fromMillisecondsSinceEpoch(entry.slot, isUtc: true),
      app: entry.app,
      domain: entry.domain,
      host: entry.host,
      node: entry.node,
      direct: entry.direct,
      up: entry.up,
      down: entry.down,
    ),
];
