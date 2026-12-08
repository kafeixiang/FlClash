import 'package:fl_clash/core/core.dart';
import 'package:flutter_test/flutter_test.dart';

GroupInfo _group(String name, {String? now}) => GroupInfo(
  name: name,
  type: 'Selector',
  now: now,
  testUrl: '',
  hidden: false,
  icon: '',
  emptyFallback: '',
);

NodeInfo _node(String name, {String type = 'ss'}) =>
    NodeInfo(name: name, type: type);

void main() {
  late ProxyBook book;

  setUp(() {
    book = ProxyBook()
      ..apply(
        ProxiesReset(
          ProxyGroupsDto(
            order: const ['G'],
            groups: [_group('G', now: 'a')],
            nodes: [_node('a'), _node('b')],
          ),
        ),
      );
  });

  List<String?> picks() => [
    for (final group in book.listing!.groups) '${group.name}:${group.now}',
  ];

  List<String> nodes() => [
    for (final node in book.listing!.nodes) '${node.name}:${node.type}',
  ];

  test('a change replaces what it names and keeps the rest', () {
    book.apply(
      ProxiesChanged(
        ProxyDelta(
          groups: [_group('G', now: 'b')],
          nodes: [_node('b', type: 'trojan')],
        ),
      ),
    );

    expect(book.listing!.order, ['G']);
    expect(picks(), ['G:b']);
    expect(nodes(), ['a:ss', 'b:trojan']);
  });

  test('a change drops what it removes and takes a new order', () {
    book.apply(
      ProxiesChanged(
        ProxyDelta(
          order: const ['H', 'G'],
          groups: [_group('H')],
          removed: const ['a'],
        ),
      ),
    );

    expect(book.listing!.order, ['H', 'G']);
    expect(picks(), ['G:a', 'H:null']);
    expect(nodes(), ['b:ss']);
  });

  test('a name can turn from a node into a group', () {
    book.apply(
      ProxiesChanged(ProxyDelta(groups: [_group('a')], removed: const ['a'])),
    );

    expect(picks(), ['G:a', 'a:null']);
    expect(nodes(), ['b:ss']);
  });

  test('a Core with no config lists nothing and leaves nothing behind', () {
    book.apply(const ProxiesReset(ProxyGroupsDto()));

    expect(book.listing, isNull);

    book.apply(
      ProxiesChanged(ProxyDelta(order: const ['H'], groups: [_group('H')])),
    );

    expect(picks(), ['H:null']);
    expect(nodes(), isEmpty);
  });

  test('a snapshot replaces everything', () {
    book.apply(
      ProxiesReset(ProxyGroupsDto(order: const ['H'], groups: [_group('H')])),
    );

    expect(book.listing!.order, ['H']);
    expect(picks(), ['H:null']);
    expect(nodes(), isEmpty);
  });
}
