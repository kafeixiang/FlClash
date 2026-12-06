part of '../action.dart';

const usageLastTimeout = Duration(seconds: 1);

@Riverpod(keepAlive: true)
UsageSpool? usageSpool(Ref ref) => service;

@Riverpod(keepAlive: true)
class UsageAction extends _$UsageAction {
  Future<void> _queue = Future.value();

  @override
  void build() {}

  /// One batch holds all the Core has, and a connection that is moving bytes
  /// never leaves it empty, so this does not take until it is.
  Future<void> collect() => _enqueue(_take);

  Future<void> collectLast() =>
      _enqueue(_takeTwice).timeout(usageLastTimeout, onTimeout: () {});

  Future<void> end() => _enqueue(() async {
    await _takeTwice();
    await ref.read(coreHandlerProvider).api.stopUsage();
  });

  /// The first may only answer a batch left over from before.
  Future<void> _takeTwice() async {
    await _take();
    await _take();
  }

  Future<void> _enqueue(Future<void> Function() step) {
    return _queue = _queue.then((_) async {
      if (!ref.mounted ||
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

  Future<void> _take() async {
    await _ingestSpooled();
    final api = ref.read(coreHandlerProvider).api;
    final batch = await api.takeUsage();
    if (batch.id == 0) {
      return;
    }
    await _ingest(batch);
    await api.ackUsage(batch.id);
  }

  /// The ones stored before a failure are dropped too: a batch is told from
  /// the last one stored only.
  Future<void> _ingestSpooled() async {
    final spool = ref.read(usageSpoolProvider);
    if (spool == null) {
      return;
    }
    final stored = <String>[];
    try {
      for (final kept in await spool.drainUsage()) {
        final batch = _parse(kept);
        if (batch != null) {
          await _ingest(batch);
        }
        stored.add(kept.file);
      }
    } finally {
      if (stored.isNotEmpty) {
        await spool.dropUsage(stored);
      }
    }
  }

  UsageBatch? _parse(SpooledUsage kept) {
    try {
      return UsageBatch.fromJson(
        json.decode(kept.batch) as Map<String, Object?>,
      );
    } catch (error) {
      commonPrint.log(
        'usage batch ${kept.file} dropped: ${compactError(error)}',
        logLevel: LogLevel.error,
      );
      return null;
    }
  }

  Future<void> _ingest(UsageBatch batch) {
    return usageDatabase.ingest(batch.id, [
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
    ]);
  }
}
