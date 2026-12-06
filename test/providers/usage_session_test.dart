import 'package:drift/native.dart';
import 'package:fl_clash/core/api/core_client.dart';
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

void main() {
  late FakeFrameChannel channel;
  late ProviderContainer container;

  UsageAction action() => container.read(usageActionProvider.notifier);

  Future<int> stored() async {
    final hours = await usageDatabase.hours(20260301);
    return hours.values.fold<int>(0, (sum, hour) => sum + hour.up);
  }

  void closeSwitch() => container
      .read(appSettingProvider.notifier)
      .update((state) => state.copyWith(trafficStatistics: false));

  setUp(() {
    usageDatabase = UsageDatabase(NativeDatabase.memory());
    channel = FakeFrameChannel();
    channel.sentListener = (message) {
      final id = message['id'];
      switch (message['method']) {
        case 'core.hello':
          channel.answerHello();
        case 'usage.take':
          channel.answer(id, _batch(7, 40));
        case 'usage.ack' || 'usage.stop':
          channel.answer(id, null);
      }
    };
    final mocks = coreMocks();
    when(() => mocks.backend.api).thenReturn(RpcCoreApi(CoreClient(channel)));
    container = ProviderContainer(
      overrides: [coreHandlerProvider.overrideWithValue(mocks.controller)],
    );
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
  });

  tearDown(() async {
    container.dispose();
    await usageDatabase.close();
  });

  test('a connected session is taken from and acked', () async {
    channel.connect();

    await action().collect();

    expect(channel.calls('usage.take'), hasLength(1));
    expect(channel.calls('usage.ack'), hasLength(1));
    expect(await stored(), 40);
  });

  test('a take for a session that is gone does not wait for the next, which '
      'counts what the switch has meanwhile closed', () async {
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

  test(
    'a take sent to a session that ends is not sent again to the next',
    () async {
      channel.sentListener = (message) {
        if (message['method'] == 'core.hello') {
          channel.answerHello();
        }
      };
      channel.connect();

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

  test('ending takes only from the session there is, then stops', () async {
    channel.connect();
    channel.disconnect();

    final step = action().end();
    await pumpEventQueue();
    channel.connect();
    await step;

    expect(channel.calls('usage.take'), isEmpty);
    expect(channel.calls('usage.stop'), hasLength(1));
    expect(await stored(), 0);
  });
}
