part of '../action.dart';

enum _SetupTaskResult { completed, handoffToCoreRestart, failed }

typedef _SetupInputs = (
  SetupState,
  PatchClashConfig,
  NetworkProps,
  SetupParams,
);

typedef BuiltProfile = ({
  String yaml,
  String md5,
  ConfigCounts counts,
  SetupBase? base,
});

@Riverpod(keepAlive: true)
class SetupAction extends _$SetupAction with _SetupTailnet {
  CoreController get _core => ref.read(coreHandlerProvider);

  @override
  final _setupScheduler = SerialTaskScheduler();
  late final _runs = RunLedger(() => ref);
  DateTime? _confirmedStart;
  Future<void>? _initialRun;
  var _resumeOnRestart = false;
  ({String digest, Set<String> names})? _outboundNames;
  _SetupInputs? _appliedInputs;
  var _lastPushDuration = Duration.zero;
  var _pendingForceApply = false;

  @override
  void build() {}

  void observeService() {
    _android?.observe();
  }

  SetupParams get _setupParams => SetupParams(
    selectedMap: ref.read(selectedMapProvider),
    options: ref.read(coreOptionsProvider),
  );

  // The selection reaches the Core through changeProxy, not through an apply.
  SetupParams get _appliedParams =>
      _setupParams.copyWith(selectedMap: const {});

  Future<bool> fullSetup() async {
    if (!ref.read(initProvider)) return true;
    ref.read(proxiesActionProvider.notifier).cancelDelayTests();
    ref.read(delayDataSourceProvider.notifier).value = {};
    final setupResult = applyProfile(force: true);
    ref.read(logsProvider.notifier).value = FixedList(maxLogsLength);
    ref.read(requestsProvider.notifier).value = ConnectionLog(
      maxRequestsLength,
    );
    ref.read(dnsQueriesProvider.notifier).value = FixedList(
      maxDnsQueriesLength,
    );
    ref.read(dnsQueryCountProvider.notifier).value = 0;
    ref.read(requestCountProvider.notifier).value = 0;
    try {
      return await setupResult;
    } catch (e, s) {
      commonPrint.log('fullSetup ===> ${compactError(e)}, $s');
      return false;
    }
  }

  RunClock get _clock => ref.read(runClockProvider.notifier);

  void _setLocalRunning(bool running) {
    if (!running) _dropPendingApply();
    _clock.setRunning(running);
  }

  void _dropPendingApply() {
    debouncer.cancel(FunctionTag.applyProfile);
    _pendingForceApply = false;
  }

  late final AndroidRun? _android = switch (ref.read(isDeveloperBuildProvider)
      ? null
      : service) {
    final service? => AndroidRun(
      _runs,
      ref,
      service,
      resetTraffic: _resetTraffic,
      dropPendingApply: _dropPendingApply,
    ),
    null => null,
  };

  /// Whether a Core restart ends the run, leaving the fresh Core to be told of it.
  bool get _endsWithCore => _android == null;

  /// With no service to have kept a run, only auto-run asks for one.
  @protected
  Future<int?> restoreService(bool autoRun) => Future.value(autoRun ? 0 : null);

  Future<void> _send(
    RunRequest run, {
    bool policy = false,
    bool preload = false,
  }) =>
      _android?.send(run, policy: policy, preload: preload) ??
      _listen(run, policy: policy, preload: preload);

  /// The desktop run is the Core's listeners.
  Future<void> _listen(
    RunRequest run, {
    required bool policy,
    required bool preload,
  }) async {
    if (!_runs.isCurrent(run) || ref.read(isDeveloperBuildProvider)) return;
    final suspended = ref.read(suspendProvider);
    bool wanted() =>
        _runs.isCurrent(run) &&
        (!run.running || ref.read(suspendProvider) == suspended);
    if (run.running && suspended && !policy) return;
    await _runs.listener.run(() async {
      if (!wanted()) return;
      final listen = run.running && !suspended;
      await setCoreRunning(listen);
      if (listen) {
        run.phase = DispatchPhase.sent;
      } else if (!run.running) {
        run.phase = DispatchPhase.stopped;
      }
      _confirm(listen ? clock.now() : null, show: wanted());
    });
  }

  Future<void> initStatus() async {
    observeService();
    if (_initialRun == null) await _restoreStatus();
    if (_initialRun == null) {
      await globalState.safeRun(() => applyProfile(force: true));
    }
    Future<void>? joined;
    while (!identical(joined, _initialRun)) {
      joined = _initialRun;
      await joined;
    }
  }

  Future<void> _restoreStatus() async {
    final previous = _runs.latest;
    final autoRun = ref.read(appSettingProvider).autoRun;
    final (revision, snapshot) =
        _android?.restore(autoRun) ?? (null, restoreService(autoRun));
    final original = RunRequest(revision: revision);
    if (revision != null) _runs.restoring = original;
    final int? time;
    try {
      time = await snapshot;
    } catch (_) {
      if (_runs.restoring == original) _runs.restoring = null;
      rethrow;
    }
    final resume = (time ?? 0) > 0;
    final digest = resume ? await preferences.getAppliedConfigMd5() : null;
    final accepted = await _runs.listener.run(() async {
      if (_runs.restoring == original) _runs.restoring = null;
      if (_runs.latest != previous ||
          _initialRun != null ||
          time == null ||
          _runs.observedStop(original)) {
        return null;
      }
      if (resume) {
        globalState.lastConfigMd5 = digest;
      }
      _beginRun(original);
      final task = _prepare(original);
      if (time > 0 && _endsWithCore) {
        _confirmedStart = DateTime.fromMillisecondsSinceEpoch(time);
        _showConfirmed();
      }
      return task;
    });
    if (accepted != null) await _initialize(accepted, resume: resume);
  }

  bool get wantsRunning => ref.read(isStartProvider) || _resumeOnRestart;

  /// The lost session gets no stop; work begun for the old run stops counting.
  void onCoreLost() {
    if (!_endsWithCore || !_clock.running) return;
    _resumeOnRestart = true;
    final lost = _runs.latest;
    _runs.latest = RunRequest(phase: DispatchPhase.sent);
    if (_runs.preparing?.target == lost) _runs.preparing?.target = _runs.latest;
    _confirmedStart = null;
    _setLocalRunning(false);
  }

  void resumeOnRestart() {
    if (_endsWithCore) {
      _resumeOnRestart = true;
    } else {
      final run = _beginRun(RunRequest());
      if (_runs.preparing case final task?) task.target = run;
    }
  }

  Future<bool> takeServiceStart() => _runs.listener.run(() async {
    if (!ref.read(initProvider) && _runs.preparing == null) return false;
    final previous = _runs.latest;
    final take = _android?.take();
    if (take == null || !await take.$2) return false;
    final accepted = RunRequest(revision: take.$1);
    if (_runs.latest == previous) {
      if (_runs.observedStop(accepted)) {
        accepted.phase = DispatchPhase.stopped;
        _runs.latest = accepted;
        return true;
      }
      unawaited(globalState.safeRun(() => _run(accepted)));
    } else {
      if (_android case final android?) {
        unawaited(globalState.safeRun(() => android.cancel(take.$1)));
      }
      return false;
    }
    return true;
  });

  Future<bool> setRunning(bool running, {bool initialize = false}) {
    if (running &&
        !initialize &&
        !ref.read(initProvider) &&
        _runs.preparing == null) {
      return Future.value(true);
    }
    return _run(
      RunRequest(phase: running ? DispatchPhase.start : DispatchPhase.stop),
      initialize: running && initialize,
    );
  }

  Future<bool> _run(RunRequest request, {bool initialize = false}) {
    _beginRun(request);
    if (!request.running) return _stop(request);
    if (_runs.preparing case final task?) {
      task.target = request;
      return Future.value(true);
    }
    if (initialize) return _initialize(_prepare(request));
    return _start(request);
  }

  RunRequest _beginRun(RunRequest run) {
    if (run.running && run.revision == null) _android?.claim(run);
    _runs.restoring = null;
    _runs.latest = run;
    _resumeOnRestart = false;
    if (_endsWithCore) _setLocalRunning(run.running);
    return run;
  }

  Preparation _prepare(RunRequest? run) {
    final task = _runs.preparing = Preparation(run);
    _initialRun = task.ended.future;
    return task;
  }

  Future<bool> _initialize(Preparation task, {bool resume = false}) async {
    var applied = false;
    try {
      applied = await applyProfile(
        force: !resume,
        preloadInvoke: () async {
          final run = await _runs.listener.run(() async {
            final handingOff = _runs.preparing == task;
            if (handingOff) _runs.preparing = null;
            if (!handingOff) return null;
            final target = task.target;
            if (target == null ||
                !_runs.isCurrent(target) ||
                !target.running ||
                _runs.observedStop(target)) {
              return null;
            }
            if (!_endsWithCore && target.phase == DispatchPhase.sent) {
              final next = RunRequest(
                phase: target.phase,
                revision: target.revision,
              )..terminalConsumed = target.terminalConsumed;
              task.target = _runs.latest = next;
              return next;
            }
            return target;
          });
          if (run != null) await _send(run, preload: true);
        },
      );
    } catch (error) {
      _reportStartFailure(task.target, error);
    }
    return _endStart(task, applied);
  }

  Future<bool> _start(RunRequest request) async {
    try {
      await _send(request);
    } catch (error) {
      if (!_runs.isCurrent(request) && _isUnanswered(error)) return true;
      _rollbackRunning(request);
      rethrow;
    }
    final applied = await inputsApplied();
    if (_runs.isCurrent(request) && !applied) {
      applyProfileDebounce(force: true, silence: true);
    }
    return true;
  }

  void _reportStartFailure(RunRequest? request, Object error) {
    if (request != null && _runs.isCurrent(request)) {
      dialogs.showBanner(
        userFacingErrorMessage(error, currentAppLocalizations),
        level: BannerLevel.error,
      );
    }
  }

  Future<bool> _endStart(Preparation task, bool applied) async {
    try {
      final rollback = await _runs.listener.run(() async {
        if (_runs.preparing == task) _runs.preparing = null;
        final run = task.target;
        if (applied || run == null || !_runs.isCurrent(run) || !run.running) {
          return null;
        }
        final reply = _android?.rollback(run);
        if (reply != null) {
          run.phase = DispatchPhase.stop;
        }
        return reply == null ? null : (reply: reply, run: run);
      });
      final run = task.target;
      if (rollback != null) {
        try {
          if (await rollback.reply && _runs.isCurrent(rollback.run)) {
            _consumeTerminal(rollback.run);
          }
        } finally {
          rollback.run.phase = DispatchPhase.stopped;
        }
      } else if (!applied &&
          _endsWithCore &&
          run != null &&
          _runs.isCurrent(run)) {
        await globalState.safeRun(() => setRunning(false));
      }
    } finally {
      task.ended.complete();
    }
    return applied;
  }

  Future<bool> _stop(RunRequest request) async {
    (Object, StackTrace)? unanswered;
    try {
      await _send(request);
    } catch (error, stackTrace) {
      if (!_isUnanswered(error)) {
        _rollbackRunning(request);
        rethrow;
      }
      unanswered = (error, stackTrace);
    } finally {
      if (!_endsWithCore) request.phase = DispatchPhase.stopped;
    }
    if (!_runs.isCurrent(request)) {
      return true;
    }
    _resetTraffic();
    // A silent Core is gone or hung; running again would proxy traffic to it.
    if (unanswered case (final error, final stackTrace)) {
      if (_endsWithCore) _confirm(null);
      Error.throwWithStackTrace(error, stackTrace);
    }
    return true;
  }

  void _resetTraffic() {
    resetCoreTraffic();
    ref.read(trafficsProvider.notifier).clear();
    ref.read(totalTrafficProvider.notifier).value = const Traffic();
  }

  void _confirm(DateTime? start, {bool show = true}) {
    _confirmedStart = start;
    if (start != null && show) _showConfirmed();
  }

  Future<bool> resetTrafficOnServiceStop(int revision, [int? control]) =>
      _runs.listener.run(() async {
        final run = _runs.operationOwner(revision, control);
        return run != null && _consumeTerminal(run);
      });

  bool _consumeTerminal(RunRequest run) {
    if (run.terminalConsumed) return false;
    run.terminalConsumed = true;
    _resetTraffic();
    return true;
  }

  bool _isUnanswered(Object error) =>
      isUnansweredCoreError(error) ||
      error is CoreMethodException && error.code == 'service_refused';

  /// An excluded SSID parks the listener without ending the run.
  void syncSuspend() {
    debouncer.call(FunctionTag.suspend, () async {
      final latest = _runs.latest;
      if (latest == null || !latest.running) return;
      if (_endsWithCore
          ? !ref.read(isStartProvider)
          : _runs.observedStop(latest)) {
        return;
      }
      try {
        await _send(latest, policy: true);
      } catch (error) {
        if (!_isUnanswered(error)) {
          rethrow;
        }
      }
    });
  }

  Future<void> restartVpn(VpnRestartTarget target) async {
    final android = _android;
    final run = _runs.latest;
    if (android == null || run == null) return;
    final restart = VpnRestart(target, android.generation);
    final control = run.revision;
    final task = _runs.preparing;
    if (task == null) await _initialRun;
    final send = await _runs.listener.run(() async {
      if (!_runs.isCurrent(run) ||
          run.revision != control ||
          run.phase != DispatchPhase.sent ||
          !android.canRestart(run, restart)) {
        return false;
      }
      if (_runs.preparing != task || task != null && task.target != run) {
        return false;
      }
      run.phase = restart;
      return task == null;
    });
    if (send) await android.send(run);
  }

  void _rollbackRunning(RunRequest request) {
    if (_endsWithCore && _runs.isCurrent(request)) {
      _showConfirmed();
    }
  }

  void _showConfirmed() {
    _clock.restoreStartTime(_confirmedStart);
    _setLocalRunning(_confirmedStart != null);
  }

  Future<void> updateConfigDebounce() async {
    debouncer.call(FunctionTag.updateConfig, updateConfig);
  }

  @protected
  Future<void> setCoreRunning(bool running) {
    return running ? _core.startListener() : _core.stopListener();
  }

  @protected
  void resetCoreTraffic() {
    _core.resetTraffic();
  }

  @visibleForTesting
  Future<void> updateConfig() async {
    await globalState.safeRun(() async {
      final patchConfig = ref.read(patchClashConfigProvider);
      final shouldContinueSetup = await requestAdmin(patchConfig.tun.enable);
      if (!shouldContinueSetup) {
        await _restartCoreAfterAuthorization();
        return;
      }
      final networkSetting = ref.read(networkSettingProvider);
      await _core.updateConfig(
        _effectivePatchConfig(patchConfig).toUpdateParams(
          authentication: networkSetting.authentication.credentials,
          options: ref.read(coreOptionsProvider),
        ),
      );
    });
  }

  @protected
  Duration get minApplyDebounce => const Duration(seconds: 2);

  /// A push held up by a rule-set download or a Core timeout says little
  /// about the load, yet would hold back every apply after it.
  @protected
  Duration get maxApplyDebounce => const Duration(seconds: 10);

  @override
  void applyProfileDebounce({bool silence = false, bool force = false}) {
    _pendingForceApply |= force;
    debouncer.call(
      FunctionTag.applyProfile,
      (silence) {
        final force = _pendingForceApply;
        _pendingForceApply = false;
        applyProfile(silence: silence, force: force);
      },
      args: [silence],
      duration: Duration(
        microseconds: _lastPushDuration.inMicroseconds.clamp(
          minApplyDebounce.inMicroseconds,
          maxApplyDebounce.inMicroseconds,
        ),
      ),
    );
  }

  void changeMode(Mode mode) {
    ref
        .read(patchClashConfigProvider.notifier)
        .update((state) => state.copyWith(mode: mode));
    if (mode == Mode.global) {
      ref
          .read(proxiesActionProvider.notifier)
          .updateCurrentGroupName(GroupName.GLOBAL.name);
    }
  }

  /// For leaving an editor: a profile whose inputs match the config the Core
  /// already runs is not rebuilt, which on a large profile takes a while.
  void autoApplyProfile() {
    runAfterFrame(() async {
      if (!await inputsApplied()) {
        await applyProfile();
      }
    });
  }

  void applyIfGlobalRulesUsed() {
    final profile = ref.read(currentProfileProvider);
    if (profile == null || profile.type == ProfileType.custom) {
      return;
    }
    applyProfileDebounce(silence: true);
  }

  /// Whether the Core runs what the current profile and settings make now.
  Future<bool> inputsApplied() async {
    final applied = _appliedInputs;
    if (applied == null) {
      return false;
    }
    final profileId = ref.read(currentProfileIdProvider);
    final SetupState setupState;
    try {
      setupState = await ref.read(setupStateProvider(profileId).future);
    } catch (_) {
      return false;
    }
    return applied ==
        (
          setupState,
          _effectivePatchConfig(ref.read(patchClashConfigProvider)),
          ref.read(networkSettingProvider),
          _appliedParams,
        );
  }

  // False means building the profile, the config write, or the Core setup
  // step failed; a profile that fails to build is still pushed to the Core
  // as the empty config so it never keeps serving the previous one.
  // authorizeCore failures still throw.
  @override
  Future<bool> applyProfile({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    final result = await _runSetup(
      force: force,
      silence: silence,
      preloadInvoke: preloadInvoke,
    );
    return result != _SetupTaskResult.failed;
  }

  Future<_SetupTaskResult> _runSetup({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    final result = await _setupScheduler.run(() {
      return _setupConfig(
        force: force,
        silence: silence,
        preloadInvoke: preloadInvoke,
        onUpdated: () async {
          await ref.read(proxiesActionProvider.notifier).updateGroups();
          await ref.read(providersProvider.notifier).syncProviders();
        },
      );
    });
    if (result != _SetupTaskResult.handoffToCoreRestart) {
      return result;
    }
    // Release the current serial task before restartCore reapplies the profile.
    final restarted = await _restartCoreAfterAuthorization();
    return restarted ? _SetupTaskResult.completed : _SetupTaskResult.failed;
  }

  Future<bool> _restartCoreAfterAuthorization() async {
    try {
      return await ref.read(coreActionProvider.notifier).restartCore();
    } catch (_) {
      _forgetTunAuthorization();
      rethrow;
    }
  }

  /// A restart asks first, as [_setupConfig] would before handing off to it:
  /// the apply inside the restart must not hand off to the restart it runs in.
  /// Returns whether it was granted now.
  Future<bool> _authorizeTunBeforeRestart() async {
    return !await requestAdmin(ref.read(patchClashConfigProvider).tun.enable);
  }

  void _forgetTunAuthorization() {
    ref.read(tunAuthorizationStateProvider.notifier).value = const TunUnasked();
  }

  Future<bool> setTun(bool enable) async {
    ref
        .read(patchClashConfigProvider.notifier)
        .update((state) => state.copyWith.tun(enable: enable));
    return true;
  }

  /// With a base, [BuiltProfile.yaml] is only the overlay the Core applies.
  Future<BuiltProfile> getProfile({
    required SetupState setupState,
    required PatchClashConfig patchConfig,
  }) async {
    final profileId = setupState.profileId;
    if (profileId == null) {
      final yaml = await encodeYamlTask(
        inboundConfigOf(
          patchConfig,
          authentication: ref
              .read(networkSettingProvider)
              .authentication
              .credentials,
        ),
      );
      return (
        yaml: yaml,
        md5: yaml.toMd5(),
        counts: configCountsOf(const {}),
        base: null,
      );
    }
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
    final appendSystemDns = networkSetting.appendSystemDns;
    final isCustom = setupState.profileType == ProfileType.custom;
    final scriptContent = isCustom ? null : await setupState.script?.content;
    final hasScript = scriptContent?.isNotEmpty == true;
    final profileBase = !isCustom && !hasScript
        ? await _core.getProfileBase(profileId)
        : null;
    Map<String, dynamic> rawConfig = isCustom
        ? {
            'proxies': appProxiesPayload(
              setupState.appProxies,
              dialers: setupState.proxyDialers,
              groups: setupState.proxyGroups,
            ),
          }
        : profileBase?.base.config ?? await _core.readConfig(profileId);
    final proxyGroups = isCustom ? setupState.proxyGroups : <ProxyGroup>[];
    final rules = isCustom ? setupState.rules : <Rule>[];
    if (hasScript) {
      rawConfig = await handleEvaluate(scriptContent!, rawConfig);
    }
    final directory = await appPath.profilesPath;
    final hasCustomExit =
        setupState.addedRules.any((rule) => rule.customExit) ||
        setupState.mitmModules.isNotEmpty;
    final injected = await _resolveInjectedProviders(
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
        appendSystemDns: appendSystemDns,
        // sing-tun points the system resolver at the TUN by default with
        // auto-route everywhere but macOS, where native does it through a
        // dynamic store entry that configd drops when the Core exits.
        defaultTunDnsMode: system.isMacOS ? 'native' : null,
        addedRules: setupState.addedRules,
        defaultUA: defaultUA,
        authentication: networkSetting.authentication.credentials,
        exitTargets: setupState.exitTargets,
        outboundNames: profileBase != null && hasCustomExit
            ? await _outboundNamesOf(profileId, profileBase.base.digest)
            : null,
        defaultExitTarget: profileBase == null
            ? null
            : lastMatchTarget(profileBase.base.matchRules),
        safeMode: ref.read(developerModeProvider),
        mitmModules: setupState.mitmModules,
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
      base: SetupBase(path: path, overlay: res.yaml),
    );
  }

  Future<Set<String>> _outboundNamesOf(int profileId, String digest) async {
    final cached = _outboundNames;
    if (cached != null && cached.digest == digest) {
      return cached.names;
    }
    final outbounds = await _core.getProfileOutbounds(profileId);
    final names = outboundNamesOf(outbounds);
    _outboundNames = (digest: digest, names: names);
    return names;
  }

  /// Only what the custom profile actually references is injected, so an
  /// app-level provider costs nothing in the profiles that never name it.
  Future<({Map<String, dynamic> proxies, Map<String, dynamic> rules})>
  _resolveInjectedProviders(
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

  Future<String> getProfileWithId(int profileId) async {
    try {
      final setupState = await ref.read(setupStateProvider(profileId).future);
      final patchClashConfig = ref.read(patchClashConfigProvider);
      final res = await getProfile(
        setupState: setupState,
        patchConfig: patchClashConfig,
      );
      return switch (res.base) {
        final base? => await _core.buildProfile(base),
        null => res.yaml,
      };
    } catch (e) {
      dialogs.showBanner(e.toString(), level: BannerLevel.error);
    }
    return '';
  }

  PatchClashConfig _effectivePatchConfig(PatchClashConfig patchConfig) {
    final trafficStatistics = ref.read(
      appSettingProvider.select((state) => state.trafficStatistics),
    );
    final resolved = trafficStatistics
        ? patchConfig.copyWith(findProcessMode: FindProcessMode.always)
        : patchConfig;
    if (ref.read(developerModeProvider)) {
      return resolved.copyWith(
        tun: resolved.tun.copyWith(enable: false),
        externalController: ExternalControllerStatus.close,
      );
    }
    final authorized = ref.read(tunAuthorizationStateProvider) is TunGrant;
    return resolved.copyWith(
      tun: resolved.tun.copyWith(enable: resolved.tun.enable && authorized),
      externalController: resolved.secret.isEmpty
          ? ExternalControllerStatus.close
          : resolved.externalController,
    );
  }

  @protected
  Future<AuthorizeCode> authorizeCore() {
    return corePrivilege.authorizeCore();
  }

  @visibleForTesting
  Future<bool> requestAdmin(bool enableTun) async {
    if (!enableTun || ref.read(developerModeProvider)) {
      return true;
    }
    final authorizationState = ref.read(tunAuthorizationStateProvider);
    if (authorizationState is! TunUnasked) {
      return true;
    }

    final authorizationNotifier = ref.read(
      tunAuthorizationStateProvider.notifier,
    );
    authorizationNotifier.value = const TunAsking();

    final code = await authorizeCore();

    switch (code) {
      case AuthorizeCode.success:
        authorizationNotifier.value = TunGrant(null);
        return false;
      case AuthorizeCode.none:
        authorizationNotifier.value = TunGrant(null);
        return true;
      case AuthorizeCode.error:
      case AuthorizeCode.insecureInstallDir:
        authorizationNotifier.value = const TunUnasked();
        ref
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith.tun(enable: false));
        dialogs.showBanner(
          currentAppLocalizations.tunAuthorizationFailed,
          level: BannerLevel.error,
        );
        return true;
    }
  }

  /// An empty profile list is left alone: it is the first-run state, and it is
  /// what the profile stream holds before its first emission.
  @visibleForTesting
  Profile? recoverMissingProfile() {
    final profileId = ref.read(currentProfileIdProvider);
    if (profileId == null) return null;
    final profiles = ref.read(profilesProvider);
    if (profiles.isEmpty) return null;
    final fallback = profiles.first;
    commonPrint.log(
      'profile $profileId is missing, falling back to ${fallback.id}',
      logLevel: LogLevel.warning,
    );
    ref.read(currentProfileIdProvider.notifier).value = fallback.id;
    return fallback;
  }

  Future<_SetupTaskResult> _setupConfig({
    bool force = false,
    bool silence = false,
    Future<void> Function()? preloadInvoke,
    FutureOr Function()? onUpdated,
  }) async {
    var profile = ref.read(currentProfileProvider) ?? recoverMissingProfile();
    // A refresh failure is surfaced by safeRun; setup keeps the old profile.
    final nextProfile = await globalState.safeRun(
      () => profile?.checkAndUpdateAndCopy(
        validate: (path, key) => _core.validateProfile(path, key),
      ),
    );
    if (nextProfile != null) {
      profile = nextProfile;
      ref.read(profilesProvider.notifier).put(nextProfile);
    }
    commonPrint.log('setup ===> ${profile?.realLabel}');
    final patchConfig = ref.read(patchClashConfigProvider);
    final shouldContinueSetup = await requestAdmin(patchConfig.tun.enable);
    if (!shouldContinueSetup) {
      return _SetupTaskResult.handoffToCoreRestart;
    }
    final pushWatch = Stopwatch()..start();
    final realPatchConfig = _effectivePatchConfig(patchConfig);
    final networkSetting = ref.read(networkSettingProvider);
    SetupState? setupState;
    final realProfile = await globalState.safeRun(() async {
      final state = await ref.read(setupStateProvider(profile?.id).future);
      setupState = state;
      return getProfile(setupState: state, patchConfig: realPatchConfig);
    }, title: 'build profile');
    final profileFailed = realProfile == null;
    final rawTailscale = ref.read(tailscaleSettingProvider);
    final resolvedTailscale = await rawTailscale.withDefaultHostname(() async {
      try {
        return await ref.read(tailnetDefaultHostnameProvider.future);
      } catch (_) {
        return '';
      }
    });
    final tailscaleDialerProxy = profile?.overrides.tailscaleDialerProxy;
    final openInbound = resolvedTailscale.openInbound(
      developerBuild: ref.read(developerModeProvider),
    );
    final tailscalePayload = resolvedTailscale.enable
        ? <String, Object?>{
            ...resolvedTailscale.coreJson(),
            if (tailscaleDialerProxy != null && tailscaleDialerProxy.isNotEmpty)
              'dialer-proxy': tailscaleDialerProxy,
            'inbound': openInbound.toJson(),
          }
        : null;
    final setupParams = _setupParams.copyWith(
      base: realProfile?.base,
      tailscale: tailscalePayload,
    );
    final inputs = switch (setupState) {
      final state? when !profileFailed => (
        state,
        realPatchConfig,
        networkSetting,
        _appliedParams.copyWith(tailscale: tailscalePayload),
      ),
      _ => null,
    };
    final tailscaleChanged =
        globalState.appliedTailnet != rawTailscale ||
        globalState.appliedTailnetHostname != resolvedTailscale.hostname ||
        globalState.appliedTailnetVia != tailscaleDialerProxy;
    final yamlString = realProfile?.yaml ?? '';
    final yamlMd5 = realProfile?.md5 ?? '';
    if (!profileFailed &&
        !tailscaleChanged &&
        yamlMd5 == globalState.lastConfigMd5 &&
        !force) {
      _appliedInputs = inputs;
      globalState.lastConfigCounts = realProfile.counts;
      await preloadInvoke?.call();
      return _SetupTaskResult.completed;
    }
    // Go answers a config it rejects by running its built-in default, which
    // has no proxies, so until this push succeeds no applied config is known.
    _appliedInputs = null;
    globalState.lastConfigMd5 = null;
    globalState.lastConfigCounts = null;
    globalState.appliedTailnet = null;
    globalState.appliedTailnetHostname = null;
    ref.invalidate(tailnetAppliedProvider);
    if (system.isAndroid) {
      await ref.read(vpnOptionsProvider.future);
      await preferences.saveShareState(ref.read(sharedStateProvider));
      await preferences.saveAppliedConfigMd5(null);
    }
    // Recaptured so _start's catch can roll back after safeRun swallows it.
    (Object, StackTrace)? handoffFailure;
    var setupFailed = false;
    await globalState.loadingRun(
      () async {
        try {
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
          try {
            await _core.setupConfig(
              params: setupParams,
              preloadInvoke: preloadInvoke,
            );
          } on CoreMethodException catch (error) {
            if (error.code != 'config_rejected') {
              rethrow;
            }
            globalState.lastConfigCounts = configCountsOf(const {});
            await globalState.safeRun(() => onUpdated?.call());
            throw MessageException(error.message);
          }
        } catch (e, s) {
          setupFailed = true;
          if (preloadInvoke != null) {
            handoffFailure = (e, s);
          }
          rethrow;
        }
        globalState.lastConfigMd5 = yamlMd5;
        globalState.appliedTailnet = rawTailscale;
        globalState.appliedTailnetHostname = resolvedTailscale.hostname;
        globalState.appliedTailnetVia = tailscaleDialerProxy;
        ref.invalidate(tailnetAppliedProvider);
        ref.invalidate(activeRulesProvider);
        globalState.lastConfigCounts =
            realProfile?.counts ?? configCountsOf(const {});
        _appliedInputs = inputs;
        if (system.isAndroid) {
          await preferences.saveAppliedConfigMd5(yamlMd5);
        }
        await onUpdated?.call();
      },
      silence: true,
      tag: !silence ? LoadingTag.proxies : null,
    );
    _lastPushDuration = pushWatch.elapsed;
    if (handoffFailure != null) {
      Error.throwWithStackTrace(handoffFailure!.$1, handoffFailure!.$2);
    }
    if (setupFailed || profileFailed) {
      return _SetupTaskResult.failed;
    }
    return _SetupTaskResult.completed;
  }
}
