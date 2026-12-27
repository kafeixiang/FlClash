import 'package:flutter/foundation.dart';

/// What one app moved to one host through one node in one slot.
@immutable
class UsageEntry {
  final int slot;
  final String app;
  final String domain;
  final String host;
  final String node;
  final bool direct;
  final int up;
  final int down;

  const UsageEntry({
    required this.slot,
    required this.app,
    required this.domain,
    required this.host,
    required this.node,
    required this.direct,
    required this.up,
    required this.down,
  });

  factory UsageEntry.fromJson(Map<String, dynamic> json) => UsageEntry(
    slot: (json['slot'] as num).toInt(),
    app: json['app'] as String? ?? '',
    domain: json['domain'] as String? ?? '',
    host: json['host'] as String? ?? '',
    node: json['node'] as String? ?? '',
    direct: json['direct'] as bool? ?? false,
    up: (json['up'] as num?)?.toInt() ?? 0,
    down: (json['down'] as num?)?.toInt() ?? 0,
  );
}

@immutable
class UsageBatch {
  final int id;
  final List<UsageEntry> entries;

  const UsageBatch({this.id = 0, this.entries = const []});

  factory UsageBatch.fromJson(Map<String, dynamic> json) => UsageBatch(
    id: (json['id'] as num?)?.toInt() ?? 0,
    entries: [
      for (final item in json['entries'] as List? ?? const [])
        UsageEntry.fromJson(Map<String, dynamic>.from(item as Map)),
    ],
  );
}
