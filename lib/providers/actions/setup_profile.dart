import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef BuiltProfile = ({
  String yaml,
  String md5,
  ConfigCounts counts,
  SetupBase? base,
});

class SetupProfileBuilder {
  ({String digest, Set<String> names})? _outboundNames;

  /// With a base, [BuiltProfile.yaml] is only the overlay the Core applies.
  Future<BuiltProfile> build({
    required Ref ref,
    required CoreController core,
    required SetupState setupState,
    required PatchClashConfig patchConfig,
  }) async {
    final profileId = setupState.profileId;
    final defaultUA = globalState.packageInfo.ua;
    final networkSetting = ref.read(
      networkSettingProvider.select(
        (state) => (
          appendSystemDns: state.appendSystemDns,
          bypassPrivateRoute: state.bypassPrivateRoute,
          authentication: state.authentication,
        ),
      ),
    );
    final isCustom = setupState.profileType == ProfileType.custom;
    final scriptContent = isCustom ? null : await setupState.script?.content;
    final hasScript = scriptContent?.isNotEmpty == true;
    final profileBase = profileId != null && !isCustom && !hasScript
        ? await core.getProfileBase(profileId)
        : null;
    Map<String, dynamic> rawConfig = isCustom
        ? {
            'proxies': appProxiesPayload(
              setupState.appProxies,
              dialers: setupState.proxyDialers,
              groups: setupState.proxyGroups,
            ),
          }
        : profileBase?.base.config ??
              (profileId == null ? {} : await core.readConfig(profileId));
    final proxyGroups = isCustom ? setupState.proxyGroups : <ProxyGroup>[];
    final rules = isCustom ? setupState.rules : <Rule>[];
    if (setupState.profileType == ProfileType.url) {
      rawConfig = sanitizeSubscriptionConfig(rawConfig);
    }
    if (hasScript) {
      rawConfig = await handleEvaluate(scriptContent!, rawConfig);
    }
    final directory = await appPath.profilesPath;
    final hasCustomExit =
        setupState.addedRules.any((rule) => rule.customExit) ||
        setupState.mitmModules.any((module) => module.policies.isNotEmpty);
    final injected = await _resolveInjectedProviders(
      ref,
      setupState,
      proxyGroups: proxyGroups,
      rules: rules,
    );
    final res = await makeRealProfileTask(
      MakeRealProfileState(
        rules: rules,
        proxyGroups: proxyGroups,
        injectedProxyProviders: injected.proxies,
        injectedRuleProviders: injected.rules,
        profilesPath: directory,
        profileId: profileId,
        rawConfig: rawConfig,
        realPatchConfig: patchConfig,
        overrides: setupState.overrides,
        bypassPrivateRoute: networkSetting.bypassPrivateRoute,
        appendSystemDns: networkSetting.appendSystemDns,
        addedRules: setupState.addedRules,
        defaultUA: defaultUA,
        authentication: networkSetting.authentication.credentials,
        exitTargets: setupState.exitTargets,
        outboundNames: switch ((profileId, profileBase)) {
          (final id?, final base?) when hasCustomExit => await _outboundNamesOf(
            core,
            id,
            base.base.digest,
          ),
          _ => null,
        },
        defaultExitTarget: profileBase == null
            ? null
            : lastMatchTarget(profileBase.base.matchRules),
        safeMode: ref.read(safeModeProvider),
        mitmModules: setupState.mitmModules,
        keepOverlay: profileBase != null,
      ),
    );
    if (profileBase == null) {
      return (yaml: res.yaml, md5: res.md5, counts: res.counts, base: null);
    }
    final (:base, :path) = profileBase;
    return (
      yaml: res.yaml,
      md5: '${res.md5}${base.digest}'.toMd5(),
      counts: (
        groups: res.counts.groups + base.proxyGroups,
        proxies: res.counts.proxies + base.proxies,
        rules: res.counts.rules + base.rules,
      ),
      base: SetupBase(path: path, overlay: res.overlay ?? const {}),
    );
  }

  Future<Set<String>> _outboundNamesOf(
    CoreController core,
    int profileId,
    String digest,
  ) async {
    final cached = _outboundNames;
    if (cached != null && cached.digest == digest) {
      return cached.names;
    }
    final outbounds = await core.getProfileOutbounds(profileId);
    final names = outboundNamesOf(outbounds);
    _outboundNames = (digest: digest, names: names);
    return names;
  }

  /// Only what the custom profile actually references is injected, so an
  /// app-level provider costs nothing in the profiles that never name it.
  Future<({Map<String, dynamic> proxies, Map<String, dynamic> rules})>
  _resolveInjectedProviders(
    Ref ref,
    SetupState setupState, {
    required List<ProxyGroup> proxyGroups,
    required List<Rule> rules,
  }) async {
    final usedProxyProviders = <String>{
      for (final proxyGroup in proxyGroups) ...?proxyGroup.use,
    };
    final usedRuleProviders = <String>{
      for (final rule in rules) ...rule.ruleSets,
      if (setupState.profileType == ProfileType.custom)
        ...setupState.overrides.ruleSets,
    };
    if (usedProxyProviders.isEmpty && usedRuleProviders.isEmpty) {
      return (
        proxies: const <String, dynamic>{},
        rules: const <String, dynamic>{},
      );
    }
    final options = setupState.overrides.proxyProviders;
    final proxies = <String, dynamic>{};
    for (final entry in setupState.profileProviders.entries) {
      if (!usedProxyProviders.contains(entry.key)) {
        continue;
      }
      proxies[entry.key] = {
        'type': 'file',
        'path': await appPath.getProfilePath(entry.value.toString()),
        ...?options[entry.key]?.definition,
      };
    }
    final clashProvidersAction = ref.read(
      clashProvidersActionProvider.notifier,
    );
    final ruleProviders = <String, dynamic>{};
    for (final provider in setupState.clashProviders) {
      if (!usedRuleProviders.contains(provider.label)) {
        continue;
      }
      final prepared = await clashProvidersAction.prepare(provider);
      ruleProviders[prepared.label] = prepared.definition(
        await prepared.corePath,
      );
    }
    return (proxies: proxies, rules: ruleProviders);
  }

  Future<Profile?> refreshCurrentProfile({
    required Ref ref,
    required CoreController core,
    required Profile? Function() recoverMissing,
  }) async {
    var profile = ref.read(currentProfileProvider) ?? recoverMissing();
    // A refresh failure is surfaced by safeRun; setup keeps the old profile.
    final nextProfile = await globalState.safeRun(
      () => profile?.checkAndUpdateAndCopy(
        validate: (path, key) => core.validateProfile(path, key),
      ),
    );
    if (nextProfile != null) {
      profile = nextProfile;
      ref.read(profilesProvider.notifier).put(nextProfile);
    }
    return profile;
  }

  Future<void> loadConfigWarnings(Ref ref, CoreController core) async {
    try {
      final warnings = await core.getConfigWarnings();
      ref.read(configWarningsStateProvider.notifier).report(warnings);
    } catch (error) {
      commonPrint.log(
        'config warnings unavailable: ${compactError(error)}',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  PatchClashConfig effectivePatchConfig(Ref ref, PatchClashConfig patchConfig) {
    if (ref.read(safeModeProvider)) {
      return patchConfig.copyWith(
        tun: patchConfig.tun.copyWith(enable: false),
        externalController: ExternalControllerStatus.close,
      );
    }
    final authorized =
        ref.read(authorizedTunEnableProvider) ==
        TunAuthorizationState.authorized;
    return patchConfig.copyWith(
      tun: patchConfig.tun.copyWith(
        enable:
            patchConfig.tun.enable &&
            authorized &&
            !ref.read(tunDisabledThisRunProvider),
      ),
      externalController: effectiveControllerOf(patchConfig, safeMode: false),
    );
  }

  /// An apply carries the host settings; a resume that applies nothing sends
  /// them too, for a Core that started from params saved before they did, and
  /// the options, which hand the CA trust a native start checked back to the
  /// app's own check.
  Future<void> patchHostSettings(
    Ref ref,
    CoreController core,
    PatchClashConfig config,
  ) async {
    try {
      await core.updateConfig(
        ConfigPatch(
          externalController: config.externalController.value,
          secret: config.secret,
          externalControllerCors: controllerCorsOf(
            config.externalControllerCors,
          ),
          hostCredential: ref.read(hostCredentialProvider),
          options: coreOptionsArgOf(ref.read(coreOptionsProvider)),
        ),
      );
    } catch (error) {
      commonPrint.log(
        'host settings: ${compactError(error)}',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  Future<void> pushToCore({
    required Ref ref,
    required CoreController core,
    required Profile? profile,
    required BuiltProfile? realProfile,
    required SetupParams setupParams,
    required Future<void> Function()? preloadInvoke,
    required FutureOr Function()? onUpdated,
  }) async {
    final yamlString = realProfile?.yaml ?? '';
    if (setupParams.base == null) {
      final configFilePath = await appPath.configFilePath;
      await File(configFilePath).writeAsStringAtomically(yamlString);
    }
    final profileId = profile?.id;
    if (profileId != null) {
      // A Core that ran elevated may have left these root-owned; it
      // reclaims them once it runs elevated again, so the config goes on.
      try {
        await appPath.ensureProviderDirs(profileId);
      } on FileSystemException catch (error) {
        commonPrint.log(
          'provider directories unavailable: ${compactError(error)}',
          logLevel: LogLevel.warning,
        );
      }
    }
    final sync = ref.read(coreStateSyncProvider);
    var outcome = ApplyOutcome.failed;
    sync.applyStarted();
    try {
      await core.setupConfig(params: setupParams, preloadInvoke: preloadInvoke);
      outcome = realProfile == null
          ? ApplyOutcome.rejected
          : ApplyOutcome.applied;
    } on CoreMethodException catch (error) {
      if (error.kind != 'rejected') {
        rethrow;
      }
      outcome = ApplyOutcome.rejected;
      await loadConfigWarnings(ref, core);
      ref.invalidate(activeRulesProvider);
      globalState.lastConfigCounts = configCountsOf(const {});
      await globalState.safeRun(() => onUpdated?.call());
      throw MessageException(error.message);
    } finally {
      sync.applyEnded(profileId, outcome: outcome);
    }
  }

  Future<void> recordApplied({
    required Ref ref,
    required CoreController core,
    required BuiltProfile? realProfile,
    required void Function() markApplied,
    required FutureOr Function()? onUpdated,
  }) async {
    final yamlMd5 = realProfile?.md5 ?? '';
    await loadConfigWarnings(ref, core);
    globalState.lastConfigMd5 = yamlMd5;
    ref.invalidate(activeRulesProvider);
    globalState.lastConfigCounts =
        realProfile?.counts ?? configCountsOf(const {});
    markApplied();
    if (system.isAndroid) {
      await preferences.saveAppliedConfigMd5(yamlMd5);
    }
    await onUpdated?.call();
  }
}
