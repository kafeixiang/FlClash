import 'dart:async';

import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/features/usage/usage_period.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show PlatformException;
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'generated/usage.g.dart';

const _topCount = 5;

/// A label with nothing to show is no label, so the package name stands.
@visibleForTesting
String? usableLabel(String? label) {
  final text = label?.trim();
  return text == null || text.isEmpty ? null : text;
}

/// Only Android records an app by package name, which has a label to show.
@riverpod
Future<String?> appLabel(Ref ref, String name) async {
  if (name.isEmpty) {
    return null;
  }
  try {
    return usableLabel(await app?.getPackageLabel(name));
  } on PlatformException {
    return null;
  }
}

typedef UsageTop = ({List<UsageRank> rows, int count});

/// [read] now and after every stored batch.
Stream<T> _watched<T>(Future<T> Function() read) async* {
  final changes = StreamController<void>();
  final updates = usageDatabase.tableUpdates().listen((_) => changes.add(null));
  try {
    yield await read();
    await for (final _ in changes.stream) {
      yield await read();
    }
  } finally {
    await updates.cancel();
    unawaited(changes.close());
  }
}

/// One sum for each bar of [range].
@riverpod
Stream<List<UsageSum>> usageBars(Ref ref, UsageRange range) {
  return _watched(() async {
    if (range.period == UsagePeriod.day) {
      final hours = await usageDatabase.hours(range.from);
      return [
        for (var hour = 0; hour < range.barCount; hour++)
          hours[hour] ?? const UsageSum(),
      ];
    }
    final days = await usageDatabase.days(range.from, range.to);
    return [
      for (var index = 0; index < range.barCount; index++)
        days[usageDay(range.dateOfBar(index))] ?? const UsageSum(),
    ];
  });
}

@riverpod
Stream<UsageTop> usageTop(Ref ref, UsageDimension dimension, int from, int to) {
  return _watched(() async {
    final rows = await usageDatabase.ranking(
      dimension,
      from,
      to,
      limit: _topCount,
    );
    final count = rows.length < _topCount
        ? rows.length
        : await usageDatabase.nameCount(dimension, from, to);
    return (rows: rows, count: count);
  });
}

typedef UsageDetail = ({
  UsageSum sum,
  List<(UsageDimension, List<UsageRank>)> parts,
});

/// The dimensions an item of [dimension] breaks down into, hosts aside.
List<UsageDimension> usageDetailDimensions(UsageDimension dimension) => [
  for (final other in [
    UsageDimension.app,
    UsageDimension.domain,
    UsageDimension.node,
  ])
    if (other != dimension) other,
];

@riverpod
Stream<UsageDetail> usageDetail(
  Ref ref,
  UsageDimension dimension,
  String name,
  int from,
  int to,
) {
  final item = (dimension: dimension, name: name);
  return _watched(() async {
    final sum = usageDatabase.sumOf(item, from, to);
    final parts = [
      for (final other in usageDetailDimensions(dimension))
        usageDatabase.ranking(other, from, to, within: item, limit: _topCount),
    ];
    final ranks = await Future.wait(parts);
    return (
      sum: await sum,
      parts: [
        for (final (index, other) in usageDetailDimensions(dimension).indexed)
          (other, ranks[index]),
      ],
    );
  });
}
