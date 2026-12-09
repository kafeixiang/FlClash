import 'dart:collection';
import 'dart:typed_data';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/models.dart';
import 'package:freezed_annotation/freezed_annotation.dart'
    show EqualUnmodifiableListView;

final class _LazyProxyBacking extends ListBase<Proxy> {
  _LazyProxyBacking(this.source, this.order);

  final List<Proxy> source;
  final Int32List order;

  @override
  int get length => order.length;

  @override
  set length(int value) {
    throw UnsupportedError('Cannot resize a lazy proxy list');
  }

  @override
  Proxy operator [](int index) => source[order[index]];

  @override
  void operator []=(int index, Proxy value) {
    throw UnsupportedError('Cannot modify a lazy proxy list');
  }
}

/// Extends [EqualUnmodifiableListView] so Freezed's [Group.all] returns it
/// directly without re-wrapping or breaking identity equality.
final class LazyProxyList extends EqualUnmodifiableListView<Proxy> {
  LazyProxyList._(this._backing) : super(_backing);

  factory LazyProxyList.sorted(List<Proxy> source, Int32List order) {
    if (source is LazyProxyList) {
      final base = source._order;
      final flat = Int32List(order.length);
      for (var i = 0; i < order.length; i++) {
        flat[i] = base[order[i]];
      }
      return LazyProxyList._(_LazyProxyBacking(source._source, flat));
    }
    return LazyProxyList._(_LazyProxyBacking(source, order));
  }

  final _LazyProxyBacking _backing;
  Int32List? _inverseOrder;

  List<Proxy> get _source => _backing.source;

  Int32List get _order => _backing.order;

  int indexOfName(String name) {
    final sourceIndex = _proxyIndexMap(_source)[name];
    if (sourceIndex == null) {
      return -1;
    }
    var inverse = _inverseOrder;
    if (inverse == null) {
      final order = _order;
      inverse = Int32List(_source.length)..fillRange(0, _source.length, -1);
      for (var i = 0; i < order.length; i++) {
        inverse[order[i]] = i;
      }
      _inverseOrder = inverse;
    }
    return sourceIndex < inverse.length ? inverse[sourceIndex] : -1;
  }

  bool containsName(String name) {
    if (_order.length == _source.length) {
      return _proxyIndexMap(_source).containsKey(name);
    }
    return indexOfName(name) >= 0;
  }
}

final _proxyIndexes = Expando<Map<String, int>>();
final _groupFallbackIndexes = Expando<Map<String, int>>();

Map<String, int> _buildProxyIndexMap(List<Proxy> proxies) {
  final map = <String, int>{};
  for (var i = 0; i < proxies.length; i++) {
    map.putIfAbsent(proxies[i].name, () => i);
  }
  return map;
}

Map<String, int> _proxyIndexMap(List<Proxy> proxies) {
  return _proxyIndexes[proxies] ??= _buildProxyIndexMap(proxies);
}

int proxyIndexOf(List<Proxy> proxies, String name) {
  if (proxies is LazyProxyList) {
    return proxies.indexOfName(name);
  }
  return _proxyIndexMap(proxies)[name] ?? -1;
}

bool isGroupMember(Group group, String proxyName) {
  final proxies = group.all;
  if (proxies.isEmpty) {
    return false;
  }
  if (proxies is LazyProxyList) {
    return proxies.containsName(proxyName);
  }
  if (identical(proxies, group.all)) {
    return _proxyIndexMap(proxies).containsKey(proxyName);
  }
  final index = _groupFallbackIndexes[group] ??= _buildProxyIndexMap(proxies);
  return index.containsKey(proxyName);
}

int _delaySortRank(int delay, {required bool isGroup}) {
  final int priority;
  if (delay > 0) {
    priority = 0;
  } else if (delay == 0) {
    priority = 1;
  } else if (delay == delayTimedOutValue) {
    priority = 2;
  } else {
    priority = 3;
  }
  final clamped = delay.clamp(-0x80000000, 0x7fffffff);
  return (priority << 40) | ((clamped + 0x80000000) << 1) | (isGroup ? 0 : 1);
}

Map<String, int> groupDelayRanks({
  required List<Group> groups,
  required String testUrl,
  required Map<String, String> selectedMap,
  required DelayMap delayMap,
}) {
  final ranks = <String, int>{};
  for (final group in groups) {
    final state = computeProxyDelayState(
      proxyName: group.name,
      testUrl: testUrl,
      groups: groups,
      selectedMap: selectedMap,
      delayMap: delayMap,
    );
    ranks[group.name] = _delaySortRank(state.delay, isGroup: state.group);
  }
  return ranks;
}

List<Proxy> fastSortProxiesByDelay({
  required List<Group> groups,
  required List<Proxy> proxies,
  required DelayMap delayMap,
  required Map<String, String> selectedMap,
  required String testUrl,
  Map<String, int>? precomputedGroupRanks,
  bool lazy = true,
}) {
  final n = proxies.length;
  if (n <= 1) {
    return proxies;
  }
  final currentDelayMap = delayMap[testUrl];
  final groupRanks =
      precomputedGroupRanks ??
      groupDelayRanks(
        groups: groups,
        testUrl: testUrl,
        selectedMap: selectedMap,
        delayMap: delayMap,
      );
  final ranks = Int64List(n);
  var sorted = true;
  var prevRank = 0;
  for (var i = 0; i < n; i++) {
    final name = proxies[i].name;
    final rank =
        groupRanks[name] ??
        _delaySortRank(currentDelayMap?[name] ?? 0, isGroup: name.isNotEmpty);
    ranks[i] = rank;
    if (i > 0 && rank < prevRank) {
      sorted = false;
    }
    prevRank = rank;
  }
  if (sorted) {
    return proxies;
  }
  final order = Int32List(n);
  for (var i = 0; i < n; i++) {
    order[i] = i;
  }
  order.sort((a, b) {
    final cmp = ranks[a].compareTo(ranks[b]);
    return cmp != 0 ? cmp : a.compareTo(b);
  });
  if (lazy) {
    return LazyProxyList.sorted(proxies, order);
  }
  return EqualUnmodifiableListView<Proxy>(
    List<Proxy>.generate(n, (i) => proxies[order[i]], growable: false),
  );
}

List<Proxy> fastSortProxiesByName(List<Proxy> proxies, {bool lazy = true}) {
  final n = proxies.length;
  if (n <= 1) {
    return proxies;
  }
  var sorted = true;
  for (var i = 1; i < n; i++) {
    if (proxies[i].name.compareTo(proxies[i - 1].name) < 0) {
      sorted = false;
      break;
    }
  }
  if (sorted) {
    return proxies;
  }
  if (!lazy) {
    final copy = List<Proxy>.of(proxies, growable: false)
      ..sort((a, b) => a.name.compareTo(b.name));
    return EqualUnmodifiableListView<Proxy>(copy);
  }
  final order = Int32List(n);
  for (var i = 0; i < n; i++) {
    order[i] = i;
  }
  order.sort((a, b) {
    final cmp = proxies[a].name.compareTo(proxies[b].name);
    return cmp != 0 ? cmp : a.compareTo(b);
  });
  return LazyProxyList.sorted(proxies, order);
}

final class _SearchHistory {
  final List<({String normalized, List<Group> groups})> stack = [];
}

/// Caches proxy search results weakly per source group list so extending or
/// backspacing a query narrows prior matches without retaining old profiles.
final class ProxySearchCache {
  static const _maxDepth = 16;

  final _bySource = Expando<_SearchHistory>();

  List<Group> filter(List<Group> sourceGroups, SearchQuery query) {
    if (query.isEmpty) {
      return sourceGroups;
    }
    final normalized = query.terms.join(' ');
    final history = _bySource[sourceGroups] ??= _SearchHistory();
    final stack = history.stack;
    List<Group> baseGroups = sourceGroups;
    while (stack.isNotEmpty) {
      final top = stack.last;
      if (top.normalized == normalized) {
        return top.groups;
      }
      if (normalized.startsWith(top.normalized)) {
        baseGroups = top.groups;
        break;
      }
      stack.removeLast();
    }
    final filtered = EqualUnmodifiableListView<Group>(
      _filterGroups(baseGroups, query),
    );
    if (stack.length >= _maxDepth) {
      stack.removeAt(0);
    }
    stack.add((normalized: normalized, groups: filtered));
    return filtered;
  }
}

List<Group> _filterGroups(List<Group> groups, SearchQuery query) {
  final terms = query.terms;
  final ascii = [for (final term in terms) _isAscii(term)];
  final result = <Group>[];
  for (final group in groups) {
    final proxies = group.all;
    final matched = <Proxy>[];
    if (terms.length == 1) {
      final term = terms[0];
      final isAsciiTerm = ascii[0];
      for (var i = 0; i < proxies.length; i++) {
        final proxy = proxies[i];
        if (_containsTerm(proxy.name, term, isAsciiTerm) ||
            _containsTerm(proxy.type, term, isAsciiTerm)) {
          matched.add(proxy);
        }
      }
    } else {
      for (var i = 0; i < proxies.length; i++) {
        final proxy = proxies[i];
        var ok = true;
        for (var t = 0; t < terms.length; t++) {
          final term = terms[t];
          final isAsciiTerm = ascii[t];
          if (!_containsTerm(proxy.name, term, isAsciiTerm) &&
              !_containsTerm(proxy.type, term, isAsciiTerm)) {
            ok = false;
            break;
          }
        }
        if (ok) {
          matched.add(proxy);
        }
      }
    }
    if (matched.isNotEmpty) {
      result.add(
        group.copyWith(all: EqualUnmodifiableListView<Proxy>(matched)),
      );
    }
  }
  return result;
}

bool _isAscii(String value) {
  for (var i = 0; i < value.length; i++) {
    if (value.codeUnitAt(i) >= 0x80) {
      return false;
    }
  }
  return true;
}

bool _containsTerm(String text, String needle, bool asciiNeedle) {
  if (!asciiNeedle) {
    return text.toLowerCase().contains(needle);
  }
  final nLen = needle.length;
  final tLen = text.length;
  if (nLen == 0) {
    return true;
  }
  if (tLen < nLen) {
    // Non-ASCII characters (e.g. U+0130) can expand under toLowerCase().
    for (var i = 0; i < tLen; i++) {
      if (text.codeUnitAt(i) >= 0x80) {
        return text.toLowerCase().contains(needle);
      }
    }
    return false;
  }
  final first = needle.codeUnitAt(0);
  final limit = tLen - nLen;
  var sawNonAscii = false;
  for (var i = 0; i <= limit; i++) {
    var c = text.codeUnitAt(i);
    if (c >= 0x80) {
      sawNonAscii = true;
      continue;
    }
    if (c >= 0x41 && c <= 0x5A) {
      c += 0x20;
    }
    if (c != first) {
      continue;
    }
    var j = 1;
    for (; j < nLen; j++) {
      var tc = text.codeUnitAt(i + j);
      if (tc >= 0x80) {
        sawNonAscii = true;
        break;
      }
      if (tc >= 0x41 && tc <= 0x5A) {
        tc += 0x20;
      }
      if (tc != needle.codeUnitAt(j)) {
        break;
      }
    }
    if (j == nLen) {
      return true;
    }
  }
  if (!sawNonAscii) {
    for (var i = limit + 1; i < tLen; i++) {
      if (text.codeUnitAt(i) >= 0x80) {
        sawNonAscii = true;
        break;
      }
    }
  }
  return sawNonAscii && text.toLowerCase().contains(needle);
}
