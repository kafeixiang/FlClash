import 'package:fl_clash/database/migration.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/mitm_module.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart';

part 'task_mesh.dart';

Future<T> decodeJSONTask<T>(String data) async {
  return compute<String, T>(_decodeJSON, data);
}

Future<T> _decodeJSON<T>(String content) async {
  return json.decode(content);
}

Future<String> encodeYamlTask<T>(T data) async {
  return compute<T, String>(_encodeYaml, data);
}

Future<String> _encodeYaml<T>(T content) async {
  return yaml.encode(content);
}

/// Throws [FormatException] when the file is not UTF-8.
Future<String?> readTextFileTask(String path) {
  return compute(_readTextFile, path);
}

String? _readTextFile(String path) {
  final file = File(path);
  if (!file.existsSync()) {
    return null;
  }
  return utf8.decode(file.readAsBytesSync());
}

Future<List<Group>> toGroupsTask(ComputeGroupsState data) async {
  return compute<ComputeGroupsState, List<Group>>(buildGroups, data);
}

@visibleForTesting
Future<List<Group>> buildGroups(ComputeGroupsState state) async {
  final proxiesData = state.proxiesData;
  final all = proxiesData.all;
  final sortType = state.sortType;
  final delayMap = state.delayMap;
  final selectedMap = state.selectedMap;
  final defaultTestUrl = state.defaultTestUrl;
  final proxies = proxiesData.proxies;
  if (proxies.isEmpty) return [];
  final groups = <Group>[];
  for (final groupName in all) {
    final raw = proxies[groupName];
    if (raw is! Map) continue;
    if (!GroupTypeExtension.valueList.contains(raw['type'])) continue;
    final memberNames = raw['all'];
    final group = Map<String, dynamic>.from(raw);
    group['all'] = memberNames is List
        ? memberNames.map((name) => proxies[name]).nonNulls.toList()
        : const [];
    groups.add(Group.fromJson(group));
  }
  return computeSort(
    groups: groups,
    sortType: sortType,
    delayMap: delayMap,
    selectedMap: selectedMap,
    defaultTestUrl: defaultTestUrl,
  );
}

Future<ClashConfig> clashConfigTask(Map<String, dynamic> data) async {
  return compute<Map<String, dynamic>, ClashConfig>(_buildClashConfig, data);
}

ClashConfig _buildClashConfig(Map<String, dynamic> configMap) {
  return ClashConfig.fromJson(configMap);
}

typedef ConfigCounts = ({int groups, int proxies, int rules});

typedef RealProfile = ({String yaml, String md5, ConfigCounts counts});

/// Counts what the Core was handed, not what the profile file declares.
ConfigCounts configCountsOf(Map<Object?, Object?> config) {
  int lengthOf(Object? value) => value is List ? value.length : 0;
  return (
    groups: lengthOf(config['proxy-groups']),
    proxies: lengthOf(config['proxies']),
    rules: lengthOf(config['rules']),
  );
}

String? lastMatchTarget(List<String> rules) =>
    matchTargetOf(rules.map(Rule.parse));

String? matchTargetOf(Iterable<Rule> rules) {
  for (final rule in rules.toList().reversed) {
    if (rule.ruleAction == RuleAction.MATCH) {
      final target = rule.ruleTarget;
      if (target != null && target.isNotEmpty) {
        return target;
      }
    }
  }
  return null;
}

Set<String> outboundNamesOf(Map<dynamic, dynamic> config) => {
  for (final key in const ['proxies', 'proxy-groups'])
    if (config[key] case final List<dynamic> items)
      for (final item in items)
        if (item case {'name': final String name}) name,
};

/// mihomo sends DIRECT what no rule matches, MATCH included.
String Function(String exit) exitTargetResolver({
  required Map<String, String> targets,
  required Set<String> outbounds,
  required String? fallback,
}) {
  bool usable(String? target) =>
      target != null &&
      (RuleTarget.ruleTargets.contains(target) || outbounds.contains(target));
  return (exit) {
    final mapped = targets[exit];
    if (usable(mapped)) {
      return mapped!;
    }
    if (outbounds.contains(exit)) {
      return exit;
    }
    return fallback ?? RuleTarget.DIRECT.value;
  };
}

Map<String, dynamic> inboundConfigOf(
  PatchClashConfig config, {
  required List<String> authentication,
}) => {
  'mixed-port': config.mixedPort,
  'port': config.port,
  'socks-port': config.socksPort,
  'redir-port': config.redirPort,
  'tproxy-port': config.tproxyPort,
  'allow-lan': config.allowLan,
  // A profile's skip-auth-prefixes could exempt loopback from authentication.
  'authentication': authentication,
  'skip-auth-prefixes': const <String>[],
};

Future<RealProfile> makeRealProfileTask(MakeRealProfileState data) async {
  return compute<MakeRealProfileState, RealProfile>(_makeRealProfileTask, data);
}

Future<RealProfile> _makeRealProfileTask(MakeRealProfileState data) async {
  final rawConfig = Map.from(data.rawConfig);
  final realPatchConfig = data.realPatchConfig;
  final profilesPath = data.profilesPath;
  final profileId = data.profileId;
  final overrides = data.overrides;
  final addedRules = data.addedRules;
  final appendSystemDns = data.appendSystemDns;
  final defaultUA = data.defaultUA;
  String getProvidersFilePathInner(String type, String key) {
    return join(
      profilesPath,
      providersDirectoryName,
      profileId.toString(),
      type,
      key.toMd5(),
    );
  }

  void confineProviders(String section, String type) {
    final providers = rawConfig[section];
    if (providers is! Map) {
      return;
    }
    for (final name in providers.keys) {
      final provider = providers[name];
      if (provider is! Map || provider['type'] == 'inline') {
        continue;
      }
      // Two providers may share a URL and differ only by header.
      final url = provider['url'];
      final hasUrl = url is String && url.isNotEmpty;
      final path = getProvidersFilePathInner(
        type,
        hasUrl ? '$name@$url' : '$section/$name',
      );
      if (hasUrl) {
        _migrateLegacyProviderFile(
          legacyPath: getProvidersFilePathInner(type, url),
          newPath: path,
        );
      }
      provider['path'] = path;
    }
  }

  rawConfig['external-controller'] =
      data.safeMode || realPatchConfig.secret.isEmpty
      ? ''
      : realPatchConfig.externalController.value;
  rawConfig['secret'] = realPatchConfig.secret;
  // mihomo serves the unix and pipe controllers without a secret, and the unix
  // one unlinks whatever sits at its path before opening it to everyone.
  rawConfig['external-controller-tls'] = '';
  rawConfig['external-controller-unix'] = '';
  rawConfig['external-controller-pipe'] = '';
  final iptables = rawConfig['iptables'];
  if (iptables is Map) {
    final inboundInterface = iptables['inbound-interface'];
    if (inboundInterface is String && inboundInterface.contains(' ')) {
      rawConfig['iptables'] = {'enable': false};
    }
  }
  rawConfig['external-ui'] = '';
  switch (realPatchConfig.interfaceNameMode) {
    case InterfaceNameMode.clear:
      rawConfig['interface-name'] = '';
    case InterfaceNameMode.follow:
      break;
    case InterfaceNameMode.custom:
      rawConfig['interface-name'] = realPatchConfig.interfaceName;
  }
  rawConfig['external-ui-url'] = '';
  rawConfig.addAll(realPatchConfig.generalOverrideJson);
  rawConfig['log-level'] = realPatchConfig.logLevel.name;
  rawConfig['keep-alive-interval'] = realPatchConfig.keepAliveInterval;
  rawConfig['keep-alive-idle'] = realPatchConfig.keepAliveIdle;
  rawConfig['disable-keep-alive'] = realPatchConfig.disableKeepAlive;
  rawConfig['routing-mark'] = realPatchConfig.routingMark;
  rawConfig.addAll(
    inboundConfigOf(realPatchConfig, authentication: data.authentication),
  );
  rawConfig['find-process-mode'] = realPatchConfig.findProcessMode.name;
  rawConfig['mode'] = realPatchConfig.mode.name;
  // auto-route is always on, so without auto-detect-interface the core sends
  // its own outbound back into the TUN unless interface-name binds it, and
  // interface-name wins over the detected interface anyway. A profile's own
  // dns-hijack may leave queries to other resolvers unhijacked, so only a
  // picked key replaces any:53.
  final tun = {
    if (rawConfig['tun'] is Map) ...rawConfig['tun'] as Map,
    'dns-hijack': defaultDnsHijack,
    ...overrides.tun.overrideJson(overrides.tunOverrideKeys),
    ...realPatchConfig.tun.coreJson,
    'auto-detect-interface': true,
  };
  if (data.bypassPrivateRoute) {
    tun['route-exclude-address'] = [
      if (tun['route-exclude-address'] case final List routes) ...routes,
      ...privateRouteAddress,
    ];
  }
  if (data.defaultTunDnsMode case final mode?
      when tun['dns-mode'] == null || tun['dns-mode'] == '') {
    tun['dns-mode'] = mode;
  }
  rawConfig['tun'] = tun;
  rawConfig['geo-auto-update'] = realPatchConfig.geoAutoUpdate;
  rawConfig['geo-update-interval'] = realPatchConfig.geoUpdateInterval;
  final snifferOverride = overrides.sniffer.overrideJson(
    overrides.snifferOverrideKeys,
  );
  if (snifferOverride.isNotEmpty) {
    rawConfig['sniffer'] = mergeSnifferOverride(
      rawConfig['sniffer'] is Map
          ? Map<String, dynamic>.from(rawConfig['sniffer'] as Map)
          : <String, dynamic>{},
      snifferOverride,
    );
  }
  if (rawConfig['sniffer']?['sniff'] != null) {
    for (final value in (rawConfig['sniffer']?['sniff'] as Map).values) {
      if (value['ports'] != null && value['ports'] is List) {
        value['ports'] =
            value['ports']?.map((item) => item.toString()).toList() ?? [];
      }
    }
  }
  final mitm = mergeMitmModules(realPatchConfig.mitm.hostname, [
    for (final module in data.mitmModules)
      parseMitmModule(
        module.content,
        values: module.arguments,
        resources: module.resources,
      ),
  ]);
  rawConfig['mitm'] = realPatchConfig.mitm.coreJson(mitm.mitm);
  if (rawConfig['profile'] == null) {
    rawConfig['profile'] = {};
  }
  void injectUnconfinedProviders(
    String section,
    Map<String, dynamic> injected,
  ) {
    if (injected.isEmpty) {
      return;
    }
    final providers = rawConfig[section];
    rawConfig[section] = {
      ...injected,
      if (providers is Map) ...providers.cast<String, dynamic>(),
    };
  }

  final attachedRuleSets = {
    for (final MapEntry(:key, :value) in mitm.ruleProviders.entries)
      if (value['type'] == 'file') key: value,
  };
  if (mitm.ruleProviders.length > attachedRuleSets.length) {
    final providers = rawConfig['rule-providers'];
    rawConfig['rule-providers'] = {
      if (providers is Map) ...providers.cast<String, dynamic>(),
      for (final MapEntry(:key, :value) in mitm.ruleProviders.entries)
        if (!attachedRuleSets.containsKey(key)) key: value,
    };
  }
  confineProviders('proxy-providers', proxiesProviderDirectoryName);
  confineProviders('rule-providers', rulesProviderDirectoryName);
  injectUnconfinedProviders('proxy-providers', data.injectedProxyProviders);
  injectUnconfinedProviders('rule-providers', {
    ...data.injectedRuleProviders,
    ...attachedRuleSets,
  });
  rawConfig['profile']['store-selected'] = false;
  rawConfig['geox-url'] = realPatchConfig.geoXUrl.raw;
  rawConfig['global-ua'] = realPatchConfig.globalUa ?? defaultUA;
  if (rawConfig['hosts'] == null) {
    rawConfig['hosts'] = {};
  }
  for (final host in realPatchConfig.hosts.entries) {
    rawConfig['hosts'][host.key] = host.value.splitByMultipleSeparators;
  }
  (rawConfig['hosts'] as Map).addAll(mitm.network.hosts);
  var rawDns = rawConfig['dns'] is Map
      ? Map<String, dynamic>.from(rawConfig['dns'] as Map)
      : <String, dynamic>{};
  final isEnableDns = rawDns['enable'] == true;
  const systemDns = 'system://';
  final dnsOverride = overrides.dns.overrideJson(overrides.dnsOverrideKeys);
  final replacesNameserver = dnsOverride.containsKey('nameserver');
  const defaultDnsUpstreams = [
    '223.5.5.5',
    '119.29.29.29',
    '8.8.4.4',
    '1.0.0.1',
  ];
  if (!isEnableDns) {
    rawDns = mergeDnsOverride(
      rawDns,
      baselineDns.overrideJson(baselineDnsOverrideKeys),
    );
  } else if (appendSystemDns &&
      !replacesNameserver &&
      !rawDns.containsKey('nameserver')) {
    rawDns['nameserver'] = [...defaultDnsUpstreams];
  }
  rawDns = mergeDnsOverride(rawDns, dnsOverride);
  mitm.network.applyToDns(rawDns);
  rawConfig['dns'] = rawDns;
  final ntpOverride = overrides.ntp.overrideJson(overrides.ntpOverrideKeys);
  if (ntpOverride.isNotEmpty) {
    final rawNtp = rawConfig['ntp'] is Map
        ? Map<String, dynamic>.from(rawConfig['ntp'] as Map)
        : <String, dynamic>{};
    rawConfig['ntp'] = {...rawNtp, ...ntpOverride};
  }
  if (appendSystemDns && rawDns['enable'] == true) {
    final existing = rawDns['nameserver'];
    if (existing is List && existing.isNotEmpty) {
      final nameserver = List<String>.from(existing);
      if (!nameserver.contains(systemDns)) {
        rawDns['nameserver'] = [...nameserver, systemDns];
      }
    }
  }
  if (data.safeMode) {
    rawConfig['listeners'] = [];
    rawConfig['tunnels'] = [];
    rawConfig['ss-config'] = '';
    rawConfig['vmess-config'] = '';
    rawConfig['tuic-server'] = {'enable': false};
    rawConfig['iptables'] = {'enable': false};
    rawConfig['dns']['listen'] = '';
    final rawNtp = rawConfig['ntp'];
    if (rawNtp is Map) {
      rawConfig['ntp'] = {
        ...Map<String, dynamic>.from(rawNtp),
        NtpOverrideKey.writeToSystem.path: false,
      };
    }
  }
  List<String> rules = [];
  if (data.rules.isEmpty) {
    if (rawConfig['rules'] != null) {
      rules = List<String>.from(rawConfig['rules']);
    }
    if (addedRules.isNotEmpty) {
      final exitTarget = exitTargetResolver(
        targets: data.exitTargets,
        outbounds: data.outboundNames ?? outboundNamesOf(rawConfig),
        fallback: data.defaultExitTarget ?? lastMatchTarget(rules),
      );
      final finalAddedRules = [
        for (final rule in addedRules)
          (rule.customExit && rule.ruleTarget != null
                  ? rule.copyWith(ruleTarget: exitTarget(rule.ruleTarget!))
                  : rule)
              .rawValue,
      ];
      rules = [...finalAddedRules, ...rules];
    }
  } else {
    rules = data.rules.map((item) => item.rawValue).toList();
  }
  if (data.proxyGroups.isNotEmpty) {
    rawConfig['proxy-groups'] = data.proxyGroups
        .map((item) => item.definition)
        .toList();
  }
  final mitmRules = mitm.exits.isEmpty
      ? mitm.rules
      : mitmRulesWithExits(
          mitm.rules,
          mitm.exits,
          exitTargetResolver(
            targets: data.exitTargets,
            outbounds: data.outboundNames ?? outboundNamesOf(rawConfig),
            fallback: data.defaultExitTarget ?? lastMatchTarget(rules),
          ),
        );
  rawConfig['rules'] = [...mitmRules, ...rules];
  final yaml = await _encodeYaml(Map<String, dynamic>.from(rawConfig));
  return (yaml: yaml, md5: yaml.toMd5(), counts: configCountsOf(rawConfig));
}

typedef ShakingStoreArgs = ({
  Iterable<int> profileIds,
  Iterable<int> scriptIds,
  Iterable<String> providerFileNames,
});

Future<List<String>> shakingProfileTask(ShakingStoreArgs data) async {
  return compute<
    ({ShakingStoreArgs args, RootIsolateToken token}),
    List<String>
  >(_shakingProfileTask, (args: data, token: RootIsolateToken.instance!));
}

Future<List<String>> _shakingProfileTask(
  ({ShakingStoreArgs args, RootIsolateToken token}) data,
) async {
  BackgroundIsolateBinaryMessenger.ensureInitialized(data.token);
  return shakeOrphanFiles(
    profileIds: data.args.profileIds,
    scriptIds: data.args.scriptIds,
    providerFileNames: data.args.providerFileNames,
    profilesDirPath: await appPath.profilesPath,
    providersDirPath: await appPath.getProvidersRootPath(),
    providerCacheDirPath: await appPath.providerCacheRootPath,
    scriptsDirPath: await appPath.scriptsDirPath,
  );
}

@visibleForTesting
List<String> shakeOrphanFiles({
  required Iterable<int> profileIds,
  required Iterable<int> scriptIds,
  required Iterable<String> providerFileNames,
  required String profilesDirPath,
  required String providersDirPath,
  required String providerCacheDirPath,
  required String scriptsDirPath,
}) {
  final List<String> targets = [];
  void scanDirectory(
    Directory dir,
    bool Function(String baseName) isLive, {
    bool includeDirectories = false,
  }) {
    if (!dir.existsSync()) return;
    final entities = dir.listSync(recursive: false, followLinks: false);

    for (final entity in entities) {
      final selected =
          entity is File || (includeDirectories && entity is Directory);
      if (!selected) {
        continue;
      }
      if (!isLive(basenameWithoutExtension(entity.path))) {
        targets.add(entity.path);
      }
    }
  }

  bool Function(String) isLiveId(Iterable<int> ids) =>
      (baseName) => ids.contains(int.tryParse(baseName));

  scanDirectory(Directory(profilesDirPath), isLiveId(profileIds));
  scanDirectory(
    Directory(providersDirPath),
    isLiveId(profileIds),
    includeDirectories: true,
  );
  scanDirectory(
    Directory(join(providerCacheDirPath, rulesProviderDirectoryName)),
    providerFileNames.toSet().contains,
  );
  scanDirectory(Directory(scriptsDirPath), isLiveId(scriptIds));
  return targets;
}

// Best-effort: a legacy url shared by two providers, or any rename failure,
// just leaves the file to be re-downloaded under the new path.
void _migrateLegacyProviderFile({
  required String legacyPath,
  required String newPath,
}) {
  if (legacyPath == newPath || File(newPath).existsSync()) {
    return;
  }
  try {
    final legacyFile = File(legacyPath);
    if (legacyFile.existsSync()) {
      Directory(dirname(newPath)).createSync(recursive: true);
      legacyFile.renameSync(newPath);
    }
  } catch (_) {}
}

Future<String> encodeLogsTask(List<Log> data) async {
  return compute<List<Log>, String>(_encodeLogsTask, data);
}

Future<String> _encodeLogsTask(List<Log> data) async {
  final logsRaw = data.map((item) => item.toString());
  final logsRawString = logsRaw.join('\n');
  return logsRawString;
}

Future<MigrationData> oldToNowTask(Map<String, Object?> data) async {
  final homeDir = await appPath.homeDirPath;
  return compute<
    ({Map<String, Object?> configMap, String sourcePath, String targetPath}),
    MigrationData
  >(_oldToNowTask, (configMap: data, sourcePath: homeDir, targetPath: homeDir));
}

Future<MigrationData> _oldToNowTask(
  ({Map<String, Object?> configMap, String sourcePath, String targetPath}) data,
) {
  return migrateLegacyConfig(
    configMap: data.configMap,
    sourcePath: data.sourcePath,
    targetPath: data.targetPath,
  );
}
