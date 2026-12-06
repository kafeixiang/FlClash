import 'dart:async';

import 'package:drift/native.dart';
import 'package:fl_clash/core/api/core_client.dart';
import 'package:fl_clash/core/api/errors.dart';
import 'package:fl_clash/core/api/rpc_core_api.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../core/api/fake_channel.dart';
import '../helpers/core_mocks.dart';

final _slot = DateTime(2026, 3, 1, 23, 45).millisecondsSinceEpoch;

Map<String, Object?> _batch(int id, int up) => {
  'id': id,
  'entries': [
    {
      'slot': _slot,
      'app': 'browser',
      'domain': 'example.com',
      'host': 'a.example.com',
      'node': 'HK',
      'direct': false,
      'up': up,
      'down': 2,
    },
  ],
};

class _Gated extends UsageDatabase {
  _Gated() : super(NativeDatabase.memory());

  final Completer<void> _gate = Completer<void>();
  bool waiting = false;
  bool _open = true;

  void hold() => _open = false;

  void release() {
    _open = true;
    _gate.complete();
  }

  @override
  Future<void> ingest(int batch, List<UsageSample> samples) async {
    if (!_open) {
      waiting = true;
      await _gate.future;
    }
    return super.ingest(batch, samples);
  }
}

void main() {
  late FakeFrameChannel channel;
  late CoreClient client;
  late RpcCoreApi api;
  late ProviderContainer container;
  late _Gated gated;

  UsageAction action() => container.read(usageActionProvider.notifier);

  Future<int> stored() async {
    final hours = await usageDatabase.hours(20260301);
    return hours.values.fold<int>(0, (sum, hour) => sum + hour.up);
  }

  void setSwitch(bool on) => container
      .read(appSettingProvider.notifier)
      .update((state) => state.copyWith(trafficStatistics: on));

  void closeSwitch() => setSwitch(false);

  void answerUsage(Map<String, Object?> message) {
    final id = message['id'];
    switch (message['method']) {
      case 'core.hello':
        channel.answerHello();
      case 'usage.take':
        channel.answer(id, _batch(7, 40));
      case 'usage.ack' || 'usage.stop':
        channel.answer(id, null);
    }
  }

  Future<void> connectReady() async {
    channel.connect();
    await client.ready();
  }

  setUp(() {
    gated = _Gated();
    usageDatabase = gated;
    channel = FakeFrameChannel()..sentListener = answerUsage;
    client = CoreClient(channel);
    api = RpcCoreApi(client);
    final mocks = coreMocks();
    when(() => mocks.backend.api).thenReturn(api);
    container = ProviderContainer(
      overrides: [coreHandlerProvider.overrideWithValue(mocks.controller)],
    );
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
  });

  tearDown(() async {
    container.dispose();
    await usageDatabase.close();
  });

  test('a session that is ready is taken from and acked', () async {
    await connectReady();

    await action().collect();

    expect(channel.calls('usage.take'), hasLength(1));
    expect(channel.calls('usage.ack'), hasLength(1));
    expect(await stored(), 40);
  });

  test('a take with no session ready does not wait for the next, which counts '
      'what the switch has meanwhile closed', () async {
    channel.connect();
    channel.disconnect();

    final step = action().collect();
    await pumpEventQueue();
    closeSwitch();
    channel.connect();
    await step;
    await pumpEventQueue();

    expect(channel.calls('usage.take'), isEmpty);
    expect(channel.calls('usage.ack'), isEmpty);
    expect(await stored(), 0);

    await action().stop();

    expect(channel.calls('usage.stop'), hasLength(1));
  });

  test('a connection whose hello is not done is not taken from, nor after it '
      'is', () async {
    channel.sentListener = (message) {};
    channel.connect();
    final hello = client.ready();
    await pumpEventQueue();

    final step = action().collect();
    await pumpEventQueue();
    closeSwitch();
    channel.answerHello();
    await hello;
    await step;
    await pumpEventQueue();

    expect(channel.calls('usage.take'), isEmpty);
    expect(channel.calls('usage.ack'), isEmpty);
    expect(await stored(), 0);
  });

  test('a take made with no connection is not sent by one that comes in the '
      'same turn', () async {
    channel.connect();
    channel.disconnect();

    final take = api.takeUsage();
    channel.connect();

    await expectLater(take, throwsA(isA<CoreMethodException>()));
    await pumpEventQueue();
    expect(channel.calls('usage.take'), isEmpty);
  });

  test('an end accepted with no session ready only stops, whatever the switch '
      'has become when it is its turn', () async {
    channel.sentListener = (message) {
      if (message['method'] != 'core.hello') {
        answerUsage(message);
      }
    };
    channel.connect();
    final waiting = action().stop();
    await pumpEventQueue();
    expect(client.readyGeneration, isNull);

    closeSwitch();
    final end = action().end();
    setSwitch(true);
    channel.answerHello();
    await waiting;
    await end;
    await pumpEventQueue();

    expect(channel.calls('usage.take'), isEmpty);
    expect(channel.calls('usage.ack'), isEmpty);
    expect(channel.calls('usage.stop'), hasLength(2));
    expect(await stored(), 0);
    expect(
      await usageDatabase.nameCount(UsageDimension.domain, 0, 99999999),
      0,
    );
  });

  test(
    'a take sent to a session that ends is not sent again to the next',
    () async {
      channel.sentListener = (message) {
        if (message['method'] == 'core.hello') {
          channel.answerHello();
        }
      };
      await connectReady();

      final step = action().collect();
      await pumpEventQueue();
      expect(channel.calls('usage.take'), hasLength(1));
      channel.disconnect();
      channel.connect();
      await step;
      await pumpEventQueue();

      expect(channel.calls('usage.take'), hasLength(1));
      expect(channel.calls('usage.ack'), isEmpty);
      expect(await stored(), 0);
    },
  );

  test('ending takes twice from the session it was accepted for, then '
      'stops', () async {
    await connectReady();

    await action().end();

    expect(channel.calls('usage.take'), hasLength(2));
    expect(channel.calls('usage.stop'), hasLength(1));
    expect(await stored(), 40);
  });

  test('an end waiting for the queue takes nothing from the session that '
      'replaced the one it was accepted for, which is stopped', () async {
    gated.hold();
    await connectReady();
    final first = action().collect();
    await pumpEventQueue();
    expect(gated.waiting, isTrue);

    closeSwitch();
    final end = action().end();
    channel.disconnect();
    await connectReady();
    gated.release();
    await first;
    await end;
    await pumpEventQueue();

    expect(channel.calls('usage.take'), hasLength(1));
    expect(channel.calls('usage.ack'), hasLength(1));
    expect(channel.calls('usage.stop'), hasLength(1));
    expect(await stored(), 40);
  });

  test('an end whose session is replaced between its takes takes no more, '
      'and the replacement is stopped', () async {
    gated.hold();
    await connectReady();
    closeSwitch();

    final end = action().end();
    await pumpEventQueue();
    expect(gated.waiting, isTrue);
    channel.disconnect();
    await connectReady();
    gated.release();
    await end;
    await pumpEventQueue();

    expect(channel.calls('usage.take'), hasLength(1));
    expect(channel.calls('usage.stop'), hasLength(1));
    expect(await stored(), 40);
  });
}
