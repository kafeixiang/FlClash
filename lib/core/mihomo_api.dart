import 'dart:async';

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';

import 'api/mesh_dto.dart';
import 'api/usage_dto.dart';
import 'controller.dart';
import 'event.dart';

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

  Future<MeshStatus> tailnetStatus() => _core.tailnetStatus();

  Stream<MeshStatus> watchTailnet() {
    late StreamController<MeshStatus> controller;
    late _TailnetEventListener listener;
    controller = StreamController<MeshStatus>(
      onListen: () {
        listener = _TailnetEventListener((status) {
          if (!controller.isClosed) {
            controller.add(status);
          }
        });
        coreEventManager.addListener(listener);
        unawaited(
          _core.tailnetStatus().then(
            (status) {
              if (!controller.isClosed) {
                controller.add(status);
              }
            },
            onError: (Object error, StackTrace stackTrace) {
              if (!controller.isClosed) {
                controller.addError(error, stackTrace);
              }
            },
          ),
        );
      },
      onCancel: () {
        coreEventManager.removeListener(listener);
        unawaited(controller.close());
      },
    );
    return controller.stream;
  }

  Future<void> loginTailnet() => _core.tailnetLogin();

  Future<void> logoutTailnet() => _core.tailnetLogout();

  Future<MeshPingResult> pingPeer(String addr, {required Duration timeout}) =>
      _core.tailnetPing(addr, timeout: timeout);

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

  int? get readySession => 1;

  Future<UsageBatch> takeUsage() => _core.takeUsage();

  Future<void> ackUsage(int id) => _core.ackUsage(id);

  Future<void> stopUsage() => _core.stopUsage();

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

final class _TailnetEventListener with CoreEventListener {
  _TailnetEventListener(this._onStatus);

  final void Function(MeshStatus status) _onStatus;

  @override
  void onTailnet(MeshStatus status) => _onStatus(status);
}
