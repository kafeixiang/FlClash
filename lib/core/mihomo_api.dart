import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';

import 'controller.dart';

enum ResourcePhase { updating, updated, unchanged, failed }

const resourceSuperseded = 'superseded';

enum FaultService {
  mixed,
  http,
  socks,
  redir,
  tproxy,
  tun,
  dns,
  mesh,
  listener,
  unknown,
}

enum FaultReason { addressInUse, addressNotAvailable, permissionDenied, other }

class ServiceFault {
  const ServiceFault({
    required this.service,
    required this.reason,
    this.name = '',
    this.address = '',
    this.message = '',
  });

  final FaultService service;
  final FaultReason reason;
  final String name;
  final String address;
  final String message;

  @override
  bool operator ==(Object other) =>
      other is ServiceFault &&
      other.service == service &&
      other.reason == reason &&
      other.name == name &&
      other.address == address &&
      other.message == message;

  @override
  int get hashCode => Object.hash(service, reason, name, address, message);
}

/// Adapts the Go/Mihomo [CoreController] to the `core.api.*` methods called by
/// shared UI and provider layers.
final class MihomoCoreApiFacade {
  const MihomoCoreApiFacade(this._core);

  final CoreController _core;

  Future<CoreCapabilities> getCapabilities() async =>
      const CoreCapabilities.everything();

  Future<CoreMemoryStats> getMemoryStats({StatsView? view}) =>
      _core.getMemoryStats();

  Future<void> releaseMemory() => _core.forceGc();

  Future<void> clearDnsCache() => _core.clearDnsCache();

  Future<void> clearEffect(int profileId) => _core.clearEffect(profileId);

  Future<List<ExternalProvider>> getExternalProviders() =>
      _core.getExternalProviders();

  Future<ExternalProvider?> getExternalProvider(String name) =>
      _core.getExternalProvider(name);

  Future<void> updateProvider(String name) =>
      _core.updateExternalProvider(name);

  Future<void> sideLoadProvider(String name, String data) =>
      _core.sideLoadExternalProvider(providerName: name, data: data);

  Future<RuleSetInfo> inspectRules(String name, {String? url}) =>
      _core.compileRuleSet(name, url: url ?? '');

  Future<String> dumpRules(String profilePath) =>
      _core.dumpRuleSet(profilePath);

  Future<RuleTable> getRules() => _core.getRules();

  Future<void> updateGeo(String kind) => _core.updateGeoData(kind);

  Future<OutboundIpResult> probeOutboundIp(
    OutboundIpParams params, {
    Duration? guard,
  }) => _core.outboundIp(params);

  Future<List<ServiceCheckItem>> probeServices(
    ServiceCheckParams params, {
    Duration? guard,
  }) => _core.serviceCheck(params);

  Future<Map<String, dynamic>?> proxyDefinition(String name) =>
      _core.getProxyDefinition(name);

  Future<Map<int, String>> validateProxies(
    List<Map<String, dynamic>> proxies,
  ) => _core.validateProxies(proxies);

  Future<Map<int, String>> validateFilters(List<String> filters) =>
      _core.validateFilters(filters);

  Future<List<String>> encodeLinks(List<Map<String, dynamic>> proxies) =>
      _core.encodeShareLinks(proxies);

  Future<List<List<Map<String, dynamic>>>> decodeLinks(List<String> lines) =>
      _core.decodeShareLinks(lines);

  Future<MitmQueryPage> queryMitmExchanges({
    int? before,
    int? since,
    required int limit,
  }) => _core.queryMitmExchanges(before: before, since: since, limit: limit);

  Future<MitmExchangeList> getMitmExchanges(int connectionId) => _core
      .getMitmExchanges(uuidOfConnectionId(connectionId) ?? '$connectionId');

  Future<MitmExchange?> getMitmExchange(int id) => _core.getMitmExchange(id);

  Future<MitmBody?> getMitmBody(int id, {required bool response}) =>
      _core.getMitmBody(id, response: response);

  Future<void> closeConnections({List<int>? ids}) async {
    if (ids == null) {
      await _core.closeConnections();
      return;
    }
    for (final id in ids) {
      final raw = uuidOfConnectionId(id);
      if (raw != null) {
        await _core.closeConnection(raw);
      }
    }
  }
}
