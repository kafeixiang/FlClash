import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:freezed_annotation/freezed_annotation.dart'
    show EqualUnmodifiableListView;

List<Group> computeSort({
  required List<Group> groups,
  required ProxiesSortType sortType,
  required DelayMap delayMap,
  required Map<String, String> selectedMap,
  required String defaultTestUrl,
  bool lazy = true,
}) {
  final delayRanksByUrl = sortType == ProxiesSortType.delay
      ? <String, Map<String, int>>{}
      : null;
  return [
    for (final group in groups)
      _sortGroup(
        group: group,
        groups: groups,
        sortType: sortType,
        delayMap: delayMap,
        selectedMap: selectedMap,
        defaultTestUrl: defaultTestUrl,
        delayRanksByUrl: delayRanksByUrl,
        lazy: lazy,
      ),
  ];
}

Group _sortGroup({
  required Group group,
  required List<Group> groups,
  required ProxiesSortType sortType,
  required DelayMap delayMap,
  required Map<String, String> selectedMap,
  required String defaultTestUrl,
  required Map<String, Map<String, int>>? delayRanksByUrl,
  required bool lazy,
}) {
  final proxies = group.all;
  final newProxies = switch (sortType) {
    ProxiesSortType.none => proxies,
    ProxiesSortType.delay => _sortGroupByDelay(
      group: group,
      groups: groups,
      proxies: proxies,
      delayMap: delayMap,
      selectedMap: selectedMap,
      defaultTestUrl: defaultTestUrl,
      delayRanksByUrl: delayRanksByUrl,
      lazy: lazy,
    ),
    ProxiesSortType.name => fastSortProxiesByName(proxies, lazy: lazy),
  };
  return group.copyWith(all: newProxies);
}

List<Proxy> _sortGroupByDelay({
  required Group group,
  required List<Group> groups,
  required List<Proxy> proxies,
  required DelayMap delayMap,
  required Map<String, String> selectedMap,
  required String defaultTestUrl,
  required Map<String, Map<String, int>>? delayRanksByUrl,
  required bool lazy,
}) {
  final testUrl = group.testUrl.takeFirstValid([defaultTestUrl]);
  final precomputed = delayRanksByUrl?[testUrl] ??= groupDelayRanks(
    groups: groups,
    testUrl: testUrl,
    selectedMap: selectedMap,
    delayMap: delayMap,
  );
  return fastSortProxiesByDelay(
    groups: groups,
    proxies: proxies,
    delayMap: delayMap,
    selectedMap: selectedMap,
    testUrl: testUrl,
    precomputedGroupRanks: precomputed,
    lazy: lazy,
  );
}

/// Built-in adapters whose delay probe always fails, so a timeout says nothing.
const _unprobeableProxyTypes = {
  'Reject',
  'RejectDrop',
  'Pass',
  'PassRule',
  'Rematch',
  'Compatible',
  'Dns',
};

List<Group> computeHideTimeout({
  required List<Group> groups,
  required List<Group> allGroups,
  required DelayMap delayMap,
  required Map<String, String> selectedMap,
  required String defaultTestUrl,
}) {
  if (delayMap.isEmpty) {
    return groups;
  }
  Set<String>? groupNames;
  List<Group>? updated;
  for (var g = 0; g < groups.length; g++) {
    final group = groups[g];
    final delays = delayMap[group.testUrl.takeFirstValid([defaultTestUrl])];
    if (delays == null || !_hasNonPositiveDelay(delays)) {
      updated?.add(group);
      continue;
    }
    groupNames ??= {for (final item in allGroups) item.name};
    final groupWithNow = allGroups.getGroup(group.name) ?? group;
    final selectedName = groupWithNow.getCurrentSelectedName(
      selectedMap[group.name] ?? '',
    );
    final proxies = group.all;
    List<Proxy>? visible;
    for (var i = 0; i < proxies.length; i++) {
      final proxy = proxies[i];
      final delay = delays[proxy.name];
      // A group's delay is its pick's, and hiding it would take away the only
      // way to choose the group where the mode does not show it on its own.
      final hidden =
          delay != null &&
          delay <= 0 &&
          proxy.name != selectedName &&
          !groupNames.contains(proxy.name) &&
          !_unprobeableProxyTypes.contains(proxy.type);
      if (hidden) {
        visible ??= proxies.sublist(0, i);
      } else if (visible != null) {
        visible.add(proxy);
      }
    }
    if (visible == null || visible.isEmpty) {
      updated?.add(group);
      continue;
    }
    updated ??= groups.sublist(0, g);
    updated.add(group.copyWith(all: EqualUnmodifiableListView<Proxy>(visible)));
  }
  return updated == null ? groups : EqualUnmodifiableListView<Group>(updated);
}

bool _hasNonPositiveDelay(Map<String, int?> delays) {
  for (final value in delays.values) {
    if (value != null && value <= 0) {
      return true;
    }
  }
  return false;
}

SelectedProxyState getRealSelectedProxyState(
  SelectedProxyState state, {
  required List<Group> groups,
  required Map<String, String> selectedMap,
}) {
  if (state.proxyName.isEmpty) return state;
  final group = groups.getGroup(state.proxyName);
  final newState = state.copyWith(group: true);
  if (group == null) return newState;
  final currentSelectedName = group.getCurrentSelectedName(
    selectedMap[newState.proxyName] ?? '',
  );
  if (currentSelectedName.isEmpty) {
    return newState;
  }
  return getRealSelectedProxyState(
    newState.copyWith(proxyName: currentSelectedName, testUrl: group.testUrl),
    groups: groups,
    selectedMap: selectedMap,
  );
}

SelectedProxyState computeRealSelectedProxyState(
  String proxyName, {
  required List<Group> groups,
  required Map<String, String> selectedMap,
}) {
  return getRealSelectedProxyState(
    SelectedProxyState(proxyName: proxyName),
    groups: groups,
    selectedMap: selectedMap,
  );
}

String delayTestKey(String testUrl, String proxyName) {
  return '$testUrl\u0000$proxyName';
}

DelayState computeProxyDelayState({
  required String proxyName,
  required String testUrl,
  required List<Group> groups,
  required Map<String, String> selectedMap,
  required DelayMap delayMap,
}) {
  final state = computeRealSelectedProxyState(
    proxyName,
    groups: groups,
    selectedMap: selectedMap,
  );
  final currentDelayMap =
      delayMap[state.testUrl.takeFirstValid([testUrl])] ?? {};
  final delay = currentDelayMap[state.proxyName];
  return DelayState(delay: delay ?? 0, group: state.group);
}
