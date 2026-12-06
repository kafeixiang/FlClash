import 'dart:async';

import 'package:drift/native.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/providers/usage.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/usage/usage.dart';
import 'package:fl_clash/views/usage/usage_all.dart';
import 'package:fl_clash/views/usage/usage_detail.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart' show Override;

import '../helpers/glyph_finders.dart';
import '../helpers/test_app.dart';

final _noon = () {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day, 12);
}();

UsageSample _sample(
  String app, {
  String? domain,
  String node = 'HK',
  int up = 1024,
}) => UsageSample(
  slot: _noon.toUtc(),
  app: app,
  domain: domain ?? '$app.example',
  host: '',
  node: node,
  direct: node == 'DIRECT',
  up: up,
  down: 1024,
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

Future<void> _pump(
  WidgetTester tester, {
  List<Override> overrides = const [],
}) async {
  tester.view.physicalSize = const Size(400, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    TestApp(
      overrides: [
        packageIconSourceProvider.overrideWithValue(null),
        ...overrides,
      ],
      child: const UsageView(),
    ),
  );
  await _until(tester, () => _shows(find.text('View all')));
}

Future<void> _openAll(WidgetTester tester, Finder entry, String title) async {
  await tester.ensureVisible(entry);
  await tester.pump();
  await tester.tap(entry);
  await _until(tester, () => _shows(find.text(title)));
  await tester.pump(const Duration(seconds: 1));
  await tester.tap(find.byGlyph(AppGlyphs.search));
  await _until(tester, () => _shows(find.byType(EditableText)));
}

Future<void> _search(WidgetTester tester, String text) async {
  await tester.enterText(find.byType(EditableText), text);
  await tester.pump(const Duration(milliseconds: 300));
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

  testWidgets('a section with more names than it shows opens all of them', (
    tester,
  ) async {
    await tester.runAsync(
      () => usageDatabase.ingest(1, [
        for (var index = 0; index < 7; index++)
          _sample('app$index', up: 1024 * (index + 1)),
      ]),
    );
    await _pump(tester);
    await _until(tester, () => find.text('View all').evaluate().length == 2);

    expect(find.text('7'), findsNWidgets(2));

    await tester.tap(find.text('View all').first);
    await _until(tester, () => _shows(find.text('app0')));

    expect(find.byType(UsageAllView), findsOneWidget);
    expect(find.text('Apps · Today'), findsOneWidget);
    for (var index = 0; index < 7; index++) {
      expect(find.text('app$index'), findsOneWidget);
    }
    expect(
      tester.getTopLeft(find.text('app6')).dy,
      lessThan(tester.getTopLeft(find.text('app0')).dy),
    );

    await tester.tap(find.text('app2'));
    final sheet = find.byType(UsageDetailSheet);
    await _until(
      tester,
      () => _shows(
        find.descendant(of: sheet, matching: find.text('app2.example')),
      ),
    );

    await _close(tester);
  });

  testWidgets('a search narrows all names to those holding its terms', (
    tester,
  ) async {
    await tester.runAsync(
      () => usageDatabase.ingest(1, [
        for (var index = 0; index < 6; index++) _sample('app$index'),
        _sample('mail', domain: 'mail.example'),
      ]),
    );
    await _pump(tester);
    await _until(tester, () => find.text('View all').evaluate().length == 2);
    await _openAll(tester, find.text('View all').at(1), 'Domains · Today');
    await _until(tester, () => _shows(find.text('app0.example')));

    await _search(tester, 'MAIL ex');
    await _until(
      tester,
      () =>
          _shows(find.text('mail.example')) &&
          !_shows(find.text('app0.example')),
    );

    await _search(tester, 'nothing');
    await _until(
      tester,
      () =>
          _shows(find.text('No matching results')) &&
          !_shows(find.text('mail.example')),
    );

    await _close(tester);
  });

  testWidgets('apps and nodes are found by the name they are shown as', (
    tester,
  ) async {
    await tester.runAsync(
      () => usageDatabase.ingest(1, [
        for (var index = 0; index < 5; index++)
          _sample('app$index', node: 'node$index'),
        _sample('com.example.mail', node: 'DIRECT'),
      ]),
    );
    await _pump(
      tester,
      overrides: [
        appLabelProvider(
          'com.example.mail',
        ).overrideWithValue(const AsyncData('Post')),
      ],
    );
    await _until(tester, () => find.text('View all').evaluate().length == 3);

    await _openAll(tester, find.text('View all').first, 'Apps · Today');
    await _search(tester, 'post');
    await _until(
      tester,
      () => _shows(find.text('Post')) && !_shows(find.text('app0')),
    );

    Navigator.of(tester.element(find.byType(UsageAllView))).pop();
    await _until(tester, () => !_shows(find.byType(UsageAllView)));
    await _openAll(tester, find.text('View all').last, 'Nodes · Today');
    await _search(tester, 'dire');
    await _until(
      tester,
      () => _shows(find.text('Direct')) && !_shows(find.text('node0')),
    );

    await _close(tester);
  });

  testWidgets('a search that cannot be read says so, not the last list', (
    tester,
  ) async {
    await tester.runAsync(usageDatabase.close);
    usageDatabase = _UnsearchableNames(NativeDatabase.memory());
    await tester.runAsync(
      () => usageDatabase.ingest(1, [
        for (var index = 0; index < 6; index++) _sample('app$index'),
      ]),
    );
    await _pump(tester);
    await _until(tester, () => find.text('View all').evaluate().length == 2);
    await _openAll(tester, find.text('View all').last, 'Domains · Today');
    await _until(tester, () => _shows(find.text('app0.example')));

    await _search(tester, 'app');
    await _until(tester, () => _shows(find.text('Error')));

    expect(find.text('app0.example'), findsNothing);

    await _close(tester);
  });

  test('all names stop at the limit and say there are more', () async {
    final day = usageDay(_noon);
    await usageDatabase.ingest(1, [
      for (var index = 0; index <= usageAllLimit; index++)
        _sample('app', domain: 'd$index.example', node: 'n$index', up: index),
    ]);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    Future<UsageAll> read(UsageDimension dimension, [String query = '']) {
      final read = Completer<UsageAll>();
      container.listen(usageAllProvider(dimension, day, day, query), (_, next) {
        if (next case AsyncData(:final value) when !read.isCompleted) {
          read.complete(value);
        }
      }, fireImmediately: true);
      return read.future;
    }

    final domains = await read(UsageDimension.domain);
    expect(domains.rows, hasLength(usageAllLimit));
    expect(domains.more, isTrue);
    expect(domains.rows.first.name, 'd$usageAllLimit.example');
    final nodes = await read(UsageDimension.node);
    expect(nodes.rows, hasLength(usageAllLimit));
    expect(nodes.more, isTrue);
    expect(nodes.rows.first.name, 'n$usageAllLimit');
    final searched = await read(UsageDimension.domain, 'd1999');
    expect(searched.rows.map((row) => row.name), ['d1999.example']);
    expect(searched.more, isFalse);
    final apps = await read(UsageDimension.app);
    expect(apps.rows, hasLength(1));
    expect(apps.more, isFalse);

    await usageDatabase.close();
  });
}

class _UnsearchableNames extends UsageDatabase {
  _UnsearchableNames(super.executor);

  @override
  Future<List<UsageRank>> ranking(
    UsageDimension dimension,
    int from,
    int to, {
    UsageItem? within,
    List<String> terms = const [],
    int? limit,
  }) async {
    if (terms.isNotEmpty) {
      throw StateError('unreadable');
    }
    return super.ranking(
      dimension,
      from,
      to,
      within: within,
      terms: terms,
      limit: limit,
    );
  }
}
