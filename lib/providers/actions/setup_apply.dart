part of '../action.dart';

enum _SetupTaskResult { completed, handoffToCoreRestart, failed }

typedef _SetupInputs = (
  SetupState,
  PatchClashConfig,
  NetworkProps,
  SetupParams,
);

typedef _BuildProfileFn =
    Future<BuiltProfile> Function({
      required SetupState setupState,
      required PatchClashConfig patchConfig,
    });

class _SetupConfigApplier {
  _SetupConfigApplier({
    required Ref Function() ref,
    required CoreController Function() core,
    required Future<bool> Function(bool enableTun) requestAdmin,
    required _BuildProfileFn buildProfile,
    required Profile? Function() recoverMissing,
  }) : _ref = ref,
       _core = core,
       _requestAdmin = requestAdmin,
       _buildProfile = buildProfile,
       _recoverMissing = recoverMissing;

  final Ref Function() _ref;
  final CoreController Function() _core;
  final Future<bool> Function(bool enableTun) _requestAdmin;
  final _BuildProfileFn _buildProfile;
  final Profile? Function() _recoverMissing;

  _SetupInputs? _appliedInputs;
  var lastPushDuration = Duration.zero;

  SetupParams get _setupParams {
    final ref = _ref();
    return SetupParams(
      selectedMap: ref.read(selectedMapProvider),
      options: ref.read(coreOptionsProvider),
      host: hostSettingsOf(
        ref.read(patchClashConfigProvider),
        credential: ref.read(hostCredentialProvider),
        safeMode: ref.read(safeModeProvider),
      ),
    );
  }

  // The selection reaches the Core through changeProxy and the host settings
  // through a patch, not through an apply.
  SetupParams get _appliedParams =>
      _setupParams.copyWith(selectedMap: const {}, host: null);

  PatchClashConfig effectivePatchConfig(PatchClashConfig patchConfig) {
    final ref = _ref();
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

  Future<bool> inputsApplied() async {
    final applied = _appliedInputs;
    if (applied == null) {
      return false;
    }
    final ref = _ref();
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
          effectivePatchConfig(ref.read(patchClashConfigProvider)),
          ref.read(networkSettingProvider),
          _appliedParams,
        );
  }

  Future<void> _loadConfigWarnings() async {
    try {
      final warnings = await _core().getConfigWarnings();
      _ref().read(configWarningsStateProvider.notifier).report(warnings);
    } catch (error) {
      commonPrint.log(
        'config warnings unavailable: ${compactError(error)}',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  /// An apply carries the host settings; a resume that applies nothing sends
  /// them too, for a Core that started from params saved before they did, and
  /// the options, which hand the CA trust a native start checked back to the
  /// app's own check.
  Future<void> _patchHostSettings(PatchClashConfig config) async {
    try {
      final ref = _ref();
      await _core().updateConfig(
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

  Future<Profile?> _refreshCurrentProfile() async {
    final ref = _ref();
    var profile = ref.read(currentProfileProvider) ?? _recoverMissing();
    // A refresh failure is surfaced by safeRun; setup keeps the old profile.
    final nextProfile = await globalState.safeRun(
      () => profile?.checkAndUpdateAndCopy(
        validate: (path, key) => _core().validateProfile(path, key),
      ),
    );
    if (nextProfile != null) {
      profile = nextProfile;
      ref.read(profilesProvider.notifier).put(nextProfile);
    }
    return profile;
  }

  Future<void> _pushToCore({
    required Profile? profile,
    required BuiltProfile? realProfile,
    required SetupParams setupParams,
    required Future<void> Function()? preloadInvoke,
    required FutureOr Function()? onUpdated,
  }) async {
    final ref = _ref();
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
      await _core().setupConfig(
        params: setupParams,
        preloadInvoke: preloadInvoke,
        onApplied: () {
          outcome = realProfile == null
              ? ApplyOutcome.rejected
              : ApplyOutcome.applied;
        },
      );
    } on CoreMethodException catch (error) {
      if (error.kind != 'rejected') {
        rethrow;
      }
      outcome = ApplyOutcome.rejected;
      await _loadConfigWarnings();
      ref.invalidate(activeRulesProvider);
      globalState.lastConfigCounts = configCountsOf(const {});
      await globalState.safeRun(() => onUpdated?.call());
      throw MessageException(error.message);
    } finally {
      sync.applyEnded(profileId, outcome: outcome);
    }
  }

  Future<void> _recordApplied({
    required BuiltProfile? realProfile,
    required _SetupInputs? inputs,
    required FutureOr Function()? onUpdated,
  }) async {
    final yamlMd5 = realProfile?.md5 ?? '';
    await _loadConfigWarnings();
    globalState.lastConfigMd5 = yamlMd5;
    _ref().invalidate(activeRulesProvider);
    globalState.lastConfigCounts =
        realProfile?.counts ?? configCountsOf(const {});
    _appliedInputs = inputs;
    if (system.isAndroid) {
      await preferences.saveAppliedConfigMd5(yamlMd5);
    }
    await onUpdated?.call();
  }

  Future<_SetupTaskResult> apply({
    bool force = false,
    bool silence = false,
    Future<void> Function()? preloadInvoke,
    FutureOr Function()? onUpdated,
  }) async {
    final ref = _ref();
    final profile = await _refreshCurrentProfile();
    commonPrint.log('setup ===> ${profile?.realLabel}');
    final patchConfig = ref.read(patchClashConfigProvider);
    final shouldContinueSetup = await _requestAdmin(patchConfig.tun.enable);
    if (!shouldContinueSetup) {
      return _SetupTaskResult.handoffToCoreRestart;
    }
    final pushWatch = Stopwatch()..start();
    final realPatchConfig = effectivePatchConfig(patchConfig);
    final networkSetting = ref.read(networkSettingProvider);
    SetupState? setupState;
    final realProfile = await globalState.safeRun(() async {
      final state = await ref.read(setupStateProvider(profile?.id).future);
      setupState = state;
      return _buildProfile(setupState: state, patchConfig: realPatchConfig);
    }, title: 'build profile');
    final profileFailed = realProfile == null;
    final setupParams = _setupParams.copyWith(base: realProfile?.base);
    final inputs = switch (setupState) {
      final state? when !profileFailed => (
        state,
        realPatchConfig,
        networkSetting,
        _appliedParams,
      ),
      _ => null,
    };
    if (realProfile != null &&
        realProfile.md5 == globalState.lastConfigMd5 &&
        !force) {
      _appliedInputs = inputs;
      globalState.lastConfigCounts = realProfile.counts;
      await preloadInvoke?.call();
      await _loadConfigWarnings();
      await _patchHostSettings(realPatchConfig);
      return _SetupTaskResult.completed;
    }
    // Go answers a config it rejects by running its built-in default, which
    // has no proxies, so until this push succeeds no applied config is known.
    _appliedInputs = null;
    globalState.lastConfigMd5 = null;
    globalState.lastConfigCounts = null;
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
          await _pushToCore(
            profile: profile,
            realProfile: realProfile,
            setupParams: setupParams,
            preloadInvoke: preloadInvoke,
            onUpdated: onUpdated,
          );
        } catch (e, s) {
          setupFailed = true;
          if (preloadInvoke != null) {
            handoffFailure = (e, s);
          }
          rethrow;
        }
        await _recordApplied(
          realProfile: realProfile,
          inputs: inputs,
          onUpdated: onUpdated,
        );
      },
      silence: true,
      tag: !silence ? LoadingTag.proxies : null,
    );
    lastPushDuration = pushWatch.elapsed;
    if (handoffFailure != null) {
      Error.throwWithStackTrace(handoffFailure!.$1, handoffFailure!.$2);
    }
    if (setupFailed || profileFailed) {
      return _SetupTaskResult.failed;
    }
    return _SetupTaskResult.completed;
  }
}
