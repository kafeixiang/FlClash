import 'dart:collection';
import 'dart:typed_data';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:freezed_annotation/freezed_annotation.dart'
    show EqualUnmodifiableListView;
import 'package:test/test.dart';

final class _CountingProxyList extends ListBase<Proxy> {
  _CountingProxyList(this._items);

  final List<Proxy> _items;
  int reads = 0;

  @override
  int get length => _items.length;

  @override
  set length(int value) {
    throw UnsupportedError('fixed');
  }

  @override
  Proxy operator [](int index) {
    reads++;
    return _items[index];
  }

  @override
  void operator []=(int index, Proxy value) {
    throw UnsupportedError('fixed');
  }
}

void main() {
  group('LazyProxyList', () {
    test(
      'attaches to Group.all without re-wrapping or eager materialization',
      () {
        final counting = _CountingProxyList(const [
          Proxy(name: 'c', type: 'ss'),
          Proxy(name: 'a', type: 'ss'),
          Proxy(name: 'b', type: 'ss'),
        ]);
        final lazy = LazyProxyList.sorted(
          counting,
          Int32List.fromList([1, 2, 0]),
        );
        final g1 = Group(name: 'G', type: GroupType.Selector, all: lazy);
        final g2 = g1.copyWith(now: '');

        expect(g1.all, isA<LazyProxyList>());
        expect(identical(g1.all, lazy), isTrue);
        expect(g1.all.length, 3);
        expect(g1 == g2.copyWith(now: g1.now), isTrue);
        expect(counting.reads, 0);

        expect(g1.all[0].name, 'a');
        expect(counting.reads, 1);
      },
    );

    test('flattens nested resorts and resolves indexOfName accurately', () {
      const source = [
        Proxy(name: 'p0', type: 'ss'),
        Proxy(name: 'p1', type: 'ss'),
        Proxy(name: 'p2', type: 'ss'),
      ];
      final first = LazyProxyList.sorted(source, Int32List.fromList([2, 0, 1]));
      final second = LazyProxyList.sorted(first, Int32List.fromList([1, 2, 0]));

      expect(second.map((p) => p.name).toList(), ['p0', 'p1', 'p2']);
      expect(second.indexOfName('p0'), 0);
      expect(second.indexOfName('p1'), 1);
      expect(second.indexOfName('p2'), 2);
      expect(second.indexOfName('missing'), -1);
      expect(second.containsName('p1'), isTrue);
      expect(second.containsName('missing'), isFalse);
    });
  });

  group('fastSortProxiesByDelay', () {
    test(
      'matches DelayState.compareTo across all delay and group boundaries',
      () {
        const testUrl = 'https://default.test';
        const nestedUrl = 'https://nested.test';
        const nestedFast = Group(
          name: 'nested-fast',
          type: GroupType.URLTest,
          now: 'leaf-fast',
          testUrl: nestedUrl,
          all: [Proxy(name: 'leaf-fast', type: 'ss')],
        );
        const nestedUntested = Group(
          name: 'nested-untested',
          type: GroupType.Selector,
          all: [Proxy(name: 'leaf-untested', type: 'ss')],
        );
        const proxies = [
          Proxy(name: '', type: 'ss'),
          Proxy(name: 'err-2', type: 'ss'),
          Proxy(name: 'err-5', type: 'ss'),
          Proxy(name: 'timeout-a', type: 'ss'),
          Proxy(name: 'timeout-b', type: 'ss'),
          Proxy(name: 'untested-a', type: 'ss'),
          Proxy(name: 'nested-untested', type: 'Selector'),
          Proxy(name: 'slow', type: 'ss'),
          Proxy(name: 'mid-a', type: 'ss'),
          Proxy(name: 'mid-b', type: 'ss'),
          Proxy(name: 'nested-fast', type: 'URLTest'),
          Proxy(name: 'fast', type: 'ss'),
        ];
        final groups = [
          const Group(name: 'main', type: GroupType.Selector, all: proxies),
          nestedFast,
          nestedUntested,
        ];
        final delayMap = <String, Map<String, int?>>{
          testUrl: {
            '': 0,
            'err-2': -2,
            'err-5': -5,
            'timeout-a': -1,
            'timeout-b': -1,
            'untested-a': 0,
            'slow': 300,
            'mid-a': 80,
            'mid-b': 80,
            'fast': 20,
          },
          nestedUrl: {'leaf-fast': 15},
        };

        final referenceStates = {
          for (final proxy in proxies)
            proxy.name: computeProxyDelayState(
              proxyName: proxy.name,
              testUrl: testUrl,
              groups: groups,
              selectedMap: const {},
              delayMap: delayMap,
            ),
        };
        final expected = List.of(proxies)
          ..sort(
            (a, b) =>
                referenceStates[a.name]!.compareTo(referenceStates[b.name]!),
          );

        final lazyActual = fastSortProxiesByDelay(
          groups: groups,
          proxies: proxies,
          delayMap: delayMap,
          selectedMap: const {},
          testUrl: testUrl,
          lazy: true,
        );
        final eagerActual = fastSortProxiesByDelay(
          groups: groups,
          proxies: proxies,
          delayMap: delayMap,
          selectedMap: const {},
          testUrl: testUrl,
          lazy: false,
        );

        expect(lazyActual, isA<LazyProxyList>());
        expect(eagerActual, isA<EqualUnmodifiableListView<Proxy>>());
        expect(eagerActual, isNot(isA<LazyProxyList>()));
        expect(
          lazyActual.map((p) => p.name).toList(),
          expected.map((p) => p.name).toList(),
        );
        expect(
          eagerActual.map((p) => p.name).toList(),
          expected.map((p) => p.name).toList(),
        );
      },
    );

    test('returns the original list untouched when already ordered', () {
      const testUrl = 'https://default.test';
      final proxies = EqualUnmodifiableListView<Proxy>(const [
        Proxy(name: 'a', type: 'ss'),
        Proxy(name: 'b', type: 'ss'),
      ]);
      final result = fastSortProxiesByDelay(
        groups: const [],
        proxies: proxies,
        delayMap: const {
          testUrl: {'a': 10, 'b': 50},
        },
        selectedMap: const {},
        testUrl: testUrl,
      );
      expect(identical(result, proxies), isTrue);
    });
  });

  group('fastSortProxiesByName', () {
    test('sorts lazily or eagerly and skips already-sorted input', () {
      const unsorted = [
        Proxy(name: 'b', type: 'ss'),
        Proxy(name: 'a', type: 'ss'),
      ];
      final lazy = fastSortProxiesByName(unsorted, lazy: true);
      final eager = fastSortProxiesByName(unsorted, lazy: false);
      expect(lazy, isA<LazyProxyList>());
      expect(eager, isNot(isA<LazyProxyList>()));
      expect(lazy.map((p) => p.name).toList(), ['a', 'b']);
      expect(eager.map((p) => p.name).toList(), ['a', 'b']);
      expect(identical(fastSortProxiesByName(eager), eager), isTrue);
    });
  });

  group('ProxySearchCache', () {
    test(
      'matches ASCII, non-ASCII, multi-term, narrows, widens, and swaps source',
      () {
        final cache = ProxySearchCache();
        final groupsA = EqualUnmodifiableListView<Group>(const [
          Group(
            name: 'Main',
            type: GroupType.Selector,
            all: [
              Proxy(name: 'HK 01', type: 'Shadowsocks'),
              Proxy(name: 'HK 02', type: 'VMess'),
              Proxy(name: '🇭🇰 香港节点', type: 'Trojan'),
              Proxy(name: '\u0130stanbul', type: 'ss'),
              Proxy(name: '\u212Aelvin', type: 'ss'),
              Proxy(name: 'JP 01', type: 'ss'),
            ],
          ),
        ]);

        List<String> names(List<Group> result) => [
          for (final group in result)
            for (final proxy in group.all) proxy.name,
        ];

        final rH = cache.filter(groupsA, SearchQuery('h'));
        final rHk = cache.filter(groupsA, SearchQuery('HK'));
        final rHkRepeat = cache.filter(groupsA, SearchQuery('  hk  '));
        final rHkVm = cache.filter(groupsA, SearchQuery('hk vmess'));
        final rBack = cache.filter(groupsA, SearchQuery('hk'));

        expect(names(rH), ['HK 01', 'HK 02']);
        expect(names(rHk), ['HK 01', 'HK 02']);
        expect(identical(rHk, rHkRepeat), isTrue);
        expect(names(rHkVm), ['HK 02']);
        expect(names(rBack), ['HK 01', 'HK 02']);

        expect(names(cache.filter(groupsA, SearchQuery('香港'))), ['🇭🇰 香港节点']);
        expect(names(cache.filter(groupsA, SearchQuery('istanbul'))), [
          '\u0130stanbul',
        ]);
        expect(names(cache.filter(groupsA, SearchQuery('kelvin'))), [
          '\u212Aelvin',
        ]);
        for (final raw in const [
          'h',
          'HK',
          'hk vmess',
          '香港',
          'istanbul',
          'kelvin',
          'ss',
        ]) {
          final query = SearchQuery(raw);
          final expected = [
            for (final proxy in groupsA.single.all)
              if (query.matches(proxy.searchFields)) proxy.name,
          ];
          expect(names(cache.filter(groupsA, query)), expected);
        }

        final groupsB = EqualUnmodifiableListView<Group>(const [
          Group(
            name: 'Main',
            type: GroupType.Selector,
            all: [Proxy(name: 'HK 99', type: 'ss')],
          ),
        ]);
        expect(names(cache.filter(groupsB, SearchQuery('hk'))), ['HK 99']);
      },
    );
  });

  group('isGroupMember', () {
    test(
      'returns false on empty groups and never leaks across group updates',
      () {
        const empty = Group(name: 'G', type: GroupType.Selector);
        expect(isGroupMember(empty, 'a'), isFalse);
        expect(empty.getCurrentSelectedName('a'), 'a');

        final first = Group(
          name: 'G',
          type: GroupType.Selector,
          now: 'b',
          all: EqualUnmodifiableListView<Proxy>(const [
            Proxy(name: 'a', type: 'ss'),
            Proxy(name: 'b', type: 'ss'),
          ]),
        );
        final updated = Group(
          name: 'G',
          type: GroupType.Selector,
          now: 'b',
          all: EqualUnmodifiableListView<Proxy>(const [
            Proxy(name: 'b', type: 'ss'),
          ]),
        );
        expect(isGroupMember(first, 'a'), isTrue);
        expect(first.getCurrentSelectedName('a'), 'a');
        expect(isGroupMember(updated, 'a'), isFalse);
        expect(updated.getCurrentSelectedName('a'), 'b');
      },
    );
  });
}
