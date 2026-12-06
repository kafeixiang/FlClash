import 'package:drift/native.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/widgets/usage_today.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/host_scaffold.dart';
import '../../helpers/test_app.dart';

UsageSample _sample(DateTime slot, {bool direct = false, int up = 1024}) =>
    UsageSample(
      slot: slot.toUtc(),
      app: 'browser',
      domain: 'browser.example',
      host: '',
      node: direct ? 'DIRECT' : 'HK',
      direct: direct,
      up: up,
      down: 1024,
    );

UsageSample _share(DateTime slot, {required bool direct, required int up}) =>
    UsageSample(
      slot: slot.toUtc(),
      app: 'browser',
      domain: 'browser.example',
      host: '',
      node: direct ? 'DIRECT' : 'HK',
      direct: direct,
      up: up,
      down: 0,
    );

// Drift answers on real async time while the view advances on the test
// clock, so each turn yields to both.
Future<void> _until(WidgetTester tester, bool Function() holds) async {
  for (var turn = 0; !holds(); turn++) {
    if (turn == 100) {
      fail('the expected state never came');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

bool _shows(Finder finder) => finder.evaluate().isNotEmpty;

Future<void> _pumpCard(WidgetTester tester) async {
  await tester.pumpWidget(
    const ProviderScope(
      child: TestApp(
        locale: Locale('en'),
        child: HostScaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 380,
              child: DashboardDensityScope(
                density: DashboardDensity.compact,
                scale: 1,
                child: UsageTodayCard(),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.runAsync(usageDatabase.close);
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  setUp(() {
    usageDatabase = UsageDatabase(NativeDatabase.memory());
  });

  testWidgets('the card sums today alone and follows new writes', (
    tester,
  ) async {
    final now = DateTime.now();
    final noon = DateTime(now.year, now.month, now.day, 12);
    await tester.runAsync(
      () => usageDatabase.ingest(1, [
        _sample(noon),
        _sample(noon, direct: true),
        _sample(noon.subtract(const Duration(days: 1)), up: 1 << 20),
      ]),
    );

    await _pumpCard(tester);
    await _until(tester, () => _shows(find.text('4 KB')));

    expect(find.text('↓ 2 KB   ↑ 2 KB'), findsOneWidget);
    expect(find.text('50% proxied'), findsOneWidget);

    await tester.runAsync(
      () => usageDatabase.ingest(2, [_sample(noon, up: 2048)]),
    );
    await _until(tester, () => _shows(find.text('7 KB')));

    expect(find.text('71% proxied'), findsOneWidget);

    await _close(tester);
  });

  testWidgets('a half percent proxied rounds up', (tester) async {
    final now = DateTime.now();
    final noon = DateTime(now.year, now.month, now.day, 12);
    await tester.runAsync(
      () => usageDatabase.ingest(1, [
        _share(noon, direct: false, up: 29),
        _share(noon, direct: true, up: 171),
      ]),
    );

    await _pumpCard(tester);
    await _until(tester, () => _shows(find.text('15% proxied')));

    await _close(tester);
  });

  testWidgets('a day that cannot be read says so', (tester) async {
    await tester.runAsync(usageDatabase.close);
    usageDatabase = _UnreadableDays(NativeDatabase.memory());

    await _pumpCard(tester);
    await _until(tester, () => _shows(find.text('Error')));

    await _close(tester);
  });
}

class _UnreadableDays extends UsageDatabase {
  _UnreadableDays(super.executor);

  @override
  Future<Map<int, UsageSum>> days(int from, int to) async =>
      throw Exception('unreadable');
}
