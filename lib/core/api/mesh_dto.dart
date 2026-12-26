import 'package:flutter/foundation.dart';

typedef _JsonMap = Map<String, Object?>;

T _enum<T extends Enum>(List<T> values, Object? name, T fallback) {
  if (name is String) {
    for (final value in values) {
      if (value.name == name) return value;
    }
  }
  return fallback;
}

List<String> _strings(Object? value) =>
    value is List ? [for (final item in value) '$item'] : const [];

_JsonMap _map(Object? value) =>
    value is Map ? Map<String, Object?>.from(value) : const {};

_JsonMap? _optionalMap(Object? value) =>
    value is Map ? Map<String, Object?>.from(value) : null;

List<T> _list<T>(Object? value, T Function(_JsonMap json) decode) =>
    value is List
    ? [for (final item in value.whereType<Map>()) decode(_map(item))]
    : const [];

enum MeshState {
  starting,
  needsLogin,
  needsApproval,
  running,
  stopped,
  failed;

  static MeshState parse(Object? name) =>
      _enum(values, name, MeshState.starting);
}

enum MeshPath {
  direct,
  relay,
  peer;

  static MeshPath parse(Object? name) => _enum(values, name, MeshPath.relay);
}

@immutable
class MeshPeer {
  final String id;
  final String name;
  final String dnsName;
  final List<String> addrs;
  final String os;
  final bool online;
  final bool exitOption;

  /// Unix milliseconds; zero when unknown.
  final int lastSeen;

  /// Unix milliseconds; zero when the key does not expire.
  final int keyExpiry;
  final List<String> routes;
  final int rx;
  final int tx;

  const MeshPeer({
    required this.id,
    required this.name,
    this.dnsName = '',
    this.addrs = const [],
    this.os = '',
    this.online = false,
    this.exitOption = false,
    this.lastSeen = 0,
    this.keyExpiry = 0,
    this.routes = const [],
    this.rx = 0,
    this.tx = 0,
  });

  factory MeshPeer.fromJson(Map<String, Object?> json) => MeshPeer(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    dnsName: json['dnsName'] as String? ?? '',
    addrs: _strings(json['addrs']),
    os: json['os'] as String? ?? '',
    online: json['online'] as bool? ?? false,
    exitOption: json['exitOption'] as bool? ?? false,
    lastSeen: (json['lastSeen'] as num?)?.toInt() ?? 0,
    keyExpiry: (json['keyExpiry'] as num?)?.toInt() ?? 0,
    routes: _strings(json['routes']),
    rx: (json['rx'] as num?)?.toInt() ?? 0,
    tx: (json['tx'] as num?)?.toInt() ?? 0,
  );
}

sealed class MeshLogin {
  const MeshLogin();

  factory MeshLogin.fromJson(Map<String, Object?> json) =>
      switch (json['state']) {
        'fetching' => const MeshLoginFetching(),
        'ready' => MeshLoginReady(json['url'] as String? ?? ''),
        'failed' => MeshLoginFailed(json['error'] as String? ?? ''),
        _ => const MeshLoginIdle(),
      };
}

final class MeshLoginIdle extends MeshLogin {
  const MeshLoginIdle();
}

final class MeshLoginFetching extends MeshLogin {
  const MeshLoginFetching();
}

final class MeshLoginReady extends MeshLogin {
  const MeshLoginReady(this.url);

  final String url;
}

final class MeshLoginFailed extends MeshLogin {
  const MeshLoginFailed(this.error);

  final String error;
}

@immutable
class MeshStatus {
  final MeshState state;
  final MeshLogin login;
  final String error;

  /// The tailnet's name.
  final String name;
  final MeshPeer? own;

  /// The `id` of the exit node in use, empty for none.
  final String exitNode;
  final List<MeshPeer> peers;

  const MeshStatus({
    required this.state,
    this.login = const MeshLoginIdle(),
    this.error = '',
    this.name = '',
    this.own,
    this.exitNode = '',
    this.peers = const [],
  });

  factory MeshStatus.fromJson(Map<String, Object?> json) => MeshStatus(
    state: MeshState.parse(json['state']),
    login: MeshLogin.fromJson(_map(json['login'])),
    error: json['error'] as String? ?? '',
    name: json['name'] as String? ?? '',
    own: switch (_optionalMap(json['own'])) {
      final own? => MeshPeer.fromJson(own),
      null => null,
    },
    exitNode: json['exitNode'] as String? ?? '',
    peers: _list(json['peers'], MeshPeer.fromJson),
  );

  /// The `ComputedName` of Tailscale's `tailcfg.Node.InitDisplayNames`, which
  /// its own clients show: a device shared in from another tailnet keeps its
  /// full name.
  String nameOf(MeshPeer peer) {
    final dns = _trimDot(peer.dnsName);
    if (dns.isEmpty) return peer.name;
    final local = _trimDot(own?.dnsName ?? '');
    if (local.isEmpty) return dns;
    final dot = local.indexOf('.');
    final suffix = '.${dot < 0 ? local : local.substring(dot + 1)}';
    return dns.length > suffix.length && dns.endsWith(suffix)
        ? dns.substring(0, dns.length - suffix.length)
        : dns;
  }

  static String _trimDot(String name) =>
      name.endsWith('.') ? name.substring(0, name.length - 1) : name;

  String get loginUrl => switch (login) {
    MeshLoginReady(:final url) => url,
    _ => '',
  };

  String get loginError => switch (login) {
    MeshLoginFailed(:final error) => error,
    _ => '',
  };

  int get onlineCount => peers.where((peer) => peer.online).length;

  MeshPeer? get exitPeer =>
      peers.where((peer) => peer.id == exitNode).firstOrNull;
}

@immutable
class MeshPingResult {
  final Duration latency;
  final MeshPath path;

  /// The address, relay region or relaying peer, as [path] says.
  final String via;

  const MeshPingResult({
    required this.latency,
    required this.path,
    this.via = '',
  });

  factory MeshPingResult.fromJson(Map<String, Object?> json) => MeshPingResult(
    latency: Duration(microseconds: (json['latencyUs'] as num?)?.toInt() ?? 0),
    path: MeshPath.parse(json['path']),
    via: json['via'] as String? ?? '',
  );
}
