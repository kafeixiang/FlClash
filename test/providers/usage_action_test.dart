import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fl_clash/core/api/core_client.dart' show coreOffloadBytes;
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../helpers/core_mocks.dart';

final _slot = DateTime(2026, 3, 1, 23, 45);
final events = <String>[];

UsageBatch _batch(int id, {int up = 1}) => UsageBatch(
  id: id,
  entries: [
    UsageEntry(
      slot: _slot.millisecondsSinceEpoch,
      app: 'browser',
      domain: 'example.com',
      host: 'a.example.com',
      node: 'HK',
      direct: false,
      up: up,
      down: 2,
    ),
  ],
);

class _Spool {
  var kept = <SpooledUsage>[];
  final dropped = <String>[];
  final calls = <String>[];
  var cleared = false;
  String? dropFailure;
  var headFailure = false;
  void Function(String file)? onDrop;

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method);
    events.add(call.method);
    switch (call.method) {
      case 'headUsage':
        if (headFailure) {
          throw PlatformException(code: 'USAGE_SPOOL');
        }
        return kept.isEmpty
            ? null
            : {'file': kept.first.file, 'batch': kept.first.batch};
      case 'dropUsage':
        final file = call.arguments as String;
        if (dropFailure == file) {
          throw PlatformException(code: 'USAGE_SPOOL');
        }
        dropped.add(file);
        onDrop?.call(file);
        kept.removeWhere((entry) => entry.file == file);
      case 'clearUsage':
        cleared = true;
        kept = [];
    }
    return null;
  }
}

SpooledUsage _kept(String file, UsageBatch batch) => (
  file: file,
  batch: json.encode({
    'id': batch.id,
    'entries': [
      for (final entry in batch.entries)
        {
          'slot': entry.slot,
          'app': entry.app,
          'domain': entry.domain,
          'host': entry.host,
          'node': entry.node,
          'direct': entry.direct,
          'up': entry.up,
          'down': entry.down,
        },
    ],
  }),
);

class _FailingBatch extends UsageDatabase {
  _FailingBatch(this.failing) : super(NativeDatabase.memory());

  int failing;

  @override
  Future<void> ingest(int batch, List<UsageSample> samples) {
    if (batch == failing) {
      throw StateError('no disk');
    }
    return super.ingest(batch, samples);
  }
}

class _SpoolAction extends UsageAction {
  @override
  Service? get spool => Service();
}

class _ExitSystemAction extends SystemAction {
  Future<void> endCore() => closeCore();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late CoreMocks mocks;
  late ProviderContainer container;
  late List<UsageBatch> waiting;
  late _Spool spool;

  UsageAction action() => container.read(usageActionProvider.notifier);

  Future<int> stored() async {
    final hours = await usageDatabase.hours(20260301);
    return hours.values.fold<int>(0, (sum, hour) => sum + hour.up);
  }

  setUp(() {
    usageDatabase = UsageDatabase(NativeDatabase.memory());
    mocks = coreMocks();
    waiting = [];
    events.clear();
    spool = _Spool();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(Service().methodChannel, spool.handle);
    when(() => mocks.api.takeUsage()).thenAnswer((_) async {
      events.add('take');
      return waiting.isEmpty ? const UsageBatch() : waiting.first;
    });
    when(() => mocks.api.ackUsage(any())).thenAnswer((invocation) async {
      events.add('ack');
      waiting.removeWhere(
        (batch) => batch.id == invocation.positionalArguments.single,
      );
    });
    when(() => mocks.api.stopUsage()).thenAnswer((_) async {});
    when(() => mocks.backend.close()).thenAnswer(
      (_) async => const CoreLifecycleResult(
        revision: 1,
        outcome: CoreLifecycleOutcome.applied,
      ),
    );
    container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(mocks.controller),
        systemActionProvider.overrideWith(_ExitSystemAction.new),
        usageActionProvider.overrideWith(_SpoolAction.new),
      ],
    );
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(Service().methodChannel, null);
    container.dispose();
    await usageDatabase.close();
  });

  test('a batch is acked only once it is stored', () async {
    waiting = [_batch(7, up: 5)];
    when(() => mocks.api.ackUsage(any())).thenAnswer((_) async {
      expect(await stored(), 5);
    });

    await action().collect();

    verify(() => mocks.api.ackUsage(7)).called(1);
    verify(() => mocks.api.takeUsage()).called(1);
  });

  test('a batch that cannot be stored stays with the Core', () async {
    waiting = [_batch(7)];
    await usageDatabase.close();
    usageDatabase = UsageDatabase(
      NativeDatabase.memory(setup: (_) => throw StateError('no disk')),
    );

    await action().collect();

    verifyNever(() => mocks.api.ackUsage(any()));
  });

  test('an empty batch is not acked', () async {
    await action().collect();

    verifyNever(() => mocks.api.ackUsage(any()));
  });

  test('without a connected Core nothing is asked', () async {
    container.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;

    await action().collect();

    verifyNever(() => mocks.api.takeUsage());
  });

  test(
    'the last collection also takes what followed a left over batch',
    () async {
      waiting = [_batch(7, up: 5), _batch(8, up: 6)];

      await action().collectLast();

      expect(await stored(), 11);
    },
  );

  test('a Core that does not answer does not hold its end', () async {
    when(
      () => mocks.api.takeUsage(),
    ).thenAnswer((_) => Completer<UsageBatch>().future);

    await action().collectLast().timeout(usageLastTimeout * 3);
  });

  test('the Core is collected before it is closed', () async {
    waiting = [_batch(7)];
    final exit =
        container.read(systemActionProvider.notifier) as _ExitSystemAction;

    await exit.endCore();

    verifyInOrder([() => mocks.api.ackUsage(7), () => mocks.backend.close()]);
  });

  test('ending the recording keeps what was counted', () async {
    waiting = [_batch(7, up: 5)];

    await action().end();

    expect(await stored(), 5);
    verifyInOrder([() => mocks.api.ackUsage(7), () => mocks.api.stopUsage()]);
  });

  test('ending takes twice, since the first may only answer a batch left '
      'over', () async {
    waiting = [_batch(7, up: 5), _batch(8, up: 6)];

    await action().end();

    expect(await stored(), 11);
    verify(() => mocks.api.stopUsage()).called(1);
  });

  test('what the service kept is stored before the Core\'s batch is, which '
      'the Core is asked for first', () async {
    spool.kept = [_kept('a.json', _batch(3, up: 4))];
    waiting = [_batch(7, up: 5)];

    await action().collect();

    expect(await stored(), 9);
    expect(events, ['headUsage', 'take', 'dropUsage', 'headUsage', 'ack']);
  });

  for (final (name, run) in <(String, Future<void> Function())>[
    ('collect', () => action().collect()),
    ('collectLast', () => action().collectLast()),
    ('end', () => action().end()),
  ]) {
    test('$name starts a Core counting before it imports what the service '
        'kept, so what comes meanwhile is counted', () async {
      var recording = false;
      when(() => mocks.api.takeUsage()).thenAnswer((_) async {
        recording = true;
        return waiting.isEmpty ? const UsageBatch() : waiting.first;
      });
      spool.kept = [
        _kept('a.json', _batch(3, up: 1)),
        _kept('b.json', _batch(4, up: 2)),
      ];
      spool.onDrop = (file) {
        if (file == 'a.json' && recording) {
          waiting = [_batch(8, up: 16)];
        }
      };

      await run();

      await action().collect();

      expect(spool.dropped, ['a.json', 'b.json']);
      expect(await stored(), 19);
    });
  }

  test('a Core batch waits for the kept ones, and comes again if they '
      'fail', () async {
    spool.kept = [
      _kept('a.json', _batch(3, up: 1)),
      _kept('b.json', _batch(4)),
    ];
    spool.dropFailure = 'a.json';
    waiting = [_batch(7, up: 5)];

    await action().collect();

    expect(await stored(), 1);
    verify(() => mocks.api.takeUsage()).called(1);
    verifyNever(() => mocks.api.ackUsage(any()));
    spool.dropFailure = null;
    await action().collect();

    expect(await stored(), 7);
    expect(spool.dropped, ['a.json', 'b.json']);
  });

  test('kept batches are stored oldest first, each dropped before the next '
      'is read', () async {
    spool.kept = [
      _kept('a.json', _batch(3, up: 1)),
      _kept('b.json', _batch(2, up: 2)),
    ];

    await action().collect();

    expect(await stored(), 3);
    expect(spool.dropped, ['a.json', 'b.json']);
    expect(spool.calls, [
      'headUsage',
      'dropUsage',
      'headUsage',
      'dropUsage',
      'headUsage',
    ]);
  });

  test('a kept batch that cannot be stored stays kept', () async {
    spool.kept = [_kept('a.json', _batch(3))];
    waiting = [_batch(7)];
    await usageDatabase.close();
    usageDatabase = UsageDatabase(
      NativeDatabase.memory(setup: (_) => throw StateError('no disk')),
    );

    await action().collect();

    expect(spool.dropped, isEmpty);
    verifyNever(() => mocks.api.ackUsage(any()));
  });

  test(
    'a restart in the middle of the kept batches counts each once',
    () async {
      await usageDatabase.close();
      final failing = _FailingBatch(5);
      usageDatabase = failing;
      spool.kept = [
        _kept('a.json', _batch(4, up: 1)),
        _kept('b.json', _batch(5, up: 2)),
        _kept('c.json', _batch(6, up: 4)),
      ];
      waiting = [_batch(9, up: 8)];

      await action().collect();

      expect(spool.dropped, ['a.json']);
      verifyNever(() => mocks.api.ackUsage(any()));
      failing.failing = 0;
      container.dispose();
      container = ProviderContainer(
        overrides: [
          coreHandlerProvider.overrideWithValue(mocks.controller),
          usageActionProvider.overrideWith(_SpoolAction.new),
        ],
      );
      container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      await action().collect();

      expect(spool.dropped, ['a.json', 'b.json', 'c.json']);
      expect(await stored(), 15);
    },
  );

  test('a batch stored but not dropped is not counted again', () async {
    spool.kept = [_kept('a.json', _batch(3, up: 4))];
    spool.dropFailure = 'a.json';
    waiting = [_batch(7, up: 5)];

    await action().collect();

    expect(await stored(), 4);
    verifyNever(() => mocks.api.ackUsage(any()));
    spool.dropFailure = null;
    await action().collect();

    expect(await stored(), 9);
    expect(spool.dropped, ['a.json']);
  });

  test(
    'a batch that cannot be read from the service holds the Core back',
    () async {
      spool.headFailure = true;
      waiting = [_batch(7)];

      await action().collect();

      verifyNever(() => mocks.api.takeUsage());
    },
  );

  test('a kept batch nobody can read is dropped', () async {
    spool.kept = [
      (file: 'a.json', batch: 'not json'),
      (file: 'b.json', batch: '{"id":"x","entries":3}'),
    ];

    await action().collect();

    expect(spool.dropped, ['a.json', 'b.json']);
  });

  test('a kept batch too large to decode in a frame is stored', () async {
    final entries = [
      for (var i = 0; i < 700; i++)
        UsageEntry(
          slot: _slot.millisecondsSinceEpoch,
          app: 'browser',
          domain: 'site$i.example.com',
          host: 'host$i.example.com',
          node: 'HK',
          direct: false,
          up: 1,
          down: 2,
        ),
    ];
    final large = _kept('a.json', UsageBatch(id: 3, entries: entries));
    expect(large.batch.length, greaterThan(coreOffloadBytes));
    spool.kept = [large];

    await action().collect();

    expect(await stored(), 700);
  });

  test(
    'the switch off keeps the Core from being asked, not the kept ones',
    () async {
      container.read(appSettingProvider.notifier).value = container
          .read(appSettingProvider)
          .copyWith(trafficStatistics: false);
      spool.kept = [_kept('a.json', _batch(3, up: 4))];
      waiting = [_batch(7, up: 5)];

      await action().collect();
      await action().collectLast();

      expect(await stored(), 4);
      verifyNever(() => mocks.api.takeUsage());
    },
  );

  test(
    'closing the switch takes a last time and stops whatever came of it',
    () async {
      container.read(appSettingProvider.notifier).value = container
          .read(appSettingProvider)
          .copyWith(trafficStatistics: false);
      waiting = [_batch(7, up: 5)];

      await action().end();

      expect(await stored(), 5);
      verifyInOrder([() => mocks.api.ackUsage(7), () => mocks.api.stopUsage()]);

      await usageDatabase.close();
      usageDatabase = _FailingBatch(8);
      waiting = [_batch(8)];
      clearInteractions(mocks.api);

      await action().end();

      verify(() => mocks.api.stopUsage()).called(1);
    },
  );

  test('a step in flight ends before the data is cleared, and no later one '
      'starts', () async {
    final answer = Completer<UsageBatch>();
    when(() => mocks.api.takeUsage()).thenAnswer((_) => answer.future);
    final step = action().collect();
    await pumpEventQueue();

    var closed = false;
    final closing = action().close().then((_) => closed = true);
    await pumpEventQueue();
    expect(closed, isFalse);
    answer.complete(_batch(7, up: 5));
    await step;
    await closing;
    clearInteractions(mocks.api);
    await action().collect();

    expect(await stored(), 5);
    verifyNever(() => mocks.api.takeUsage());
  });

  test('without a service the Core is asked as it was', () async {
    final bare = ProviderContainer(
      overrides: [coreHandlerProvider.overrideWithValue(mocks.controller)],
    );
    addTearDown(bare.dispose);
    bare.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    waiting = [_batch(7, up: 5)];

    await bare.read(usageActionProvider.notifier).collect();

    expect(await stored(), 5);
    expect(spool.calls, isEmpty);
  });

  test('the switch is read after the kept batches are asked for, so a close '
      'made meanwhile keeps the Core untouched', () async {
    waiting = [_batch(7, up: 5)];

    final step = action().collect();
    scheduleMicrotask(
      () => container
          .read(appSettingProvider.notifier)
          .update((state) => state.copyWith(trafficStatistics: false)),
    );
    await step;

    verifyNever(() => mocks.api.takeUsage());
    verifyNever(() => mocks.api.ackUsage(any()));
    expect(await stored(), 0);
  });

  test('a stop is sent without taking, even with the switch off', () async {
    container.read(appSettingProvider.notifier).value = container
        .read(appSettingProvider)
        .copyWith(trafficStatistics: false);
    waiting = [_batch(7, up: 5)];

    await action().stop();

    verify(() => mocks.api.stopUsage()).called(1);
    verifyNever(() => mocks.api.takeUsage());
    container.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
    clearInteractions(mocks.api);
    await action().stop();
    verifyNever(() => mocks.api.stopUsage());
  });

  test('two batches stored, the second not yet dropped, count once after a '
      'restart', () async {
    spool.kept = [
      _kept('a.json', _batch(3, up: 1)),
      _kept('b.json', _batch(4, up: 2)),
    ];
    spool.dropFailure = 'b.json';

    await action().collect();

    expect(spool.dropped, ['a.json']);
    expect(await stored(), 3);
    spool.dropFailure = null;
    container.dispose();
    container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(mocks.controller),
        usageActionProvider.overrideWith(_SpoolAction.new),
      ],
    );
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    await action().collect();

    expect(spool.dropped, ['a.json', 'b.json']);
    expect(await stored(), 3);
  });
}
