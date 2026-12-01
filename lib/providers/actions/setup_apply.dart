part of '../action.dart';

enum _SetupTaskResult { completed, needsFreshSession, failed }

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
    required bool Function(DesktopCoreSession? session) admitsTun,
    required _BuildProfileFn buildProfile,
    required Profile? Function() recoverMissing,
  }) : _readRef = ref,
       _core = core,
       _requestAdmin = requestAdmin,
       _admitsTun = admitsTun,
       _buildProfile = buildProfile,
       _recoverMissing = recoverMissing;

  final Ref Function() _readRef;
  final CoreController Function() _core;
  final Future<bool> Function(bool enableTun) _requestAdmin;
  final bool Function(DesktopCoreSession? session) _admitsTun;
  final _BuildProfileFn _buildProfile;
  final Profile? Function() _recoverMissing;

  _SetupInputs? _appliedInputs;
  var lastPushDuration = Duration.zero;

  Ref get _ref => _readRef();

  SetupParams get _setupParams => SetupParams(
    selectedMap: _ref.read(selectedMapProvider),
    options: _ref.read(coreOptionsProvider),
    host: hostSettingsOf(
      _ref.read(patchClashConfigProvider),
      credential: _ref.read(hostCredentialProvider),
      safeMode: _ref.read(safeModeProvider),
    ),
  );

  // The selection reaches the Core through changeProxy and the host settings
  // through a patch, not through an apply.
  SetupParams get _appliedParams =>
      _setupParams.copyWith(selectedMap: const {}, host: null);

  /// What [session] is to run; a write of it goes to that session only.
  PatchClashConfig effectivePatchConfig(
    PatchClashConfig patchConfig,
    DesktopCoreSession? session,
  ) {
    if (_ref.read(safeModeProvider)) {
      return patchConfig.copyWith(
        tun: patchConfig.tun.copyWith(enable: false),
        externalController: ExternalControllerStatus.close,
      );
    }
    return patchConfig.copyWith(
      tun: patchConfig.tun.copyWith(
        enable: patchConfig.tun.enable && _admitsTun(session),
      ),
      externalController: effectiveControllerOf(patchConfig, safeMode: false),
    );
  }

  Future<bool> inputsApplied() async {
    final applied = _appliedInputs;
    if (applied == null) {
      return false;
    }
    final profileId = _ref.read(currentProfileIdProvider);
    final SetupState setupState;
    try {
      setupState = await _ref.read(setupStateProvider(profileId).future);
    } catch (_) {
      return false;
    }
    return applied ==
        (
          setupState,
          effectivePatchConfig(
            _ref.read(patchClashConfigProvider),
            _core().session,
          ),
          _ref.read(networkSettingProvider),
          _appliedParams,
        );
  }

  Future<void> _loadConfigWarnings() async {
    try {
      final warnings = await _core().getConfigWarnings();
      _ref.read(configWarningsStateProvider.notifier).report(warnings);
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
  Future<void> _patchHostSettings(
    PatchClashConfig config,
    DesktopCoreSession? session,
  ) async {
    try {
      await _core().updateConfig(
        ConfigPatch(
          externalController: config.externalController.value,
          secret: config.secret,
          externalControllerCors: controllerCorsOf(
            config.externalControllerCors,
          ),
          hostCredential: _ref.read(hostCredentialProvider),
          options: coreOptionsArgOf(_ref.read(coreOptionsProvider)),
        ),
        generation: session?.connectionGeneration,
      );
    } catch (error) {
      commonPrint.log(
        'host settings: ${compactError(error)}',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  Future<Profile?> _refreshCurrentProfile() async {
    var profile = _ref.read(currentProfileProvider) ?? _recoverMissing();
    // A refresh failure is surfaced by safeRun; setup keeps the old profile.
    final nextProfile = await globalState.safeRun(
      () => profile?.checkAndUpdateAndCopy(
        validate: (path, key) => _core().validateProfile(path, key),
      ),
    );
    if (nextProfile != null) {
      profile = nextProfile;
      _ref.read(profilesProvider.notifier).put(nextProfile);
    }
    return profile;
  }

  Future<void> _pushToCore({
    required Profile? profile,
    required BuiltProfile? realProfile,
    required SetupParams setupParams,
    required DesktopCoreSession? session,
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
    final sync = _ref.read(coreStateSyncProvider);
    var outcome = ApplyOutcome.failed;
    sync.applyStarted();
    try {
      await _core().setupConfig(
        params: setupParams,
        generation: session?.connectionGeneration,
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
      _ref.invalidate(activeRulesProvider);
      globalState.lastConfigCounts = configCountsOf(const {});
      await globalState.safeRun(() => onUpdated?.call());
      throw MessageException(error.message);
    } finally {
      sync.applyEnded(profileId, outcome: outcome);
      if (realProfile == null && outcome == ApplyOutcome.rejected) {
        try {
          await preferences.saveAppliedConfigMark(
            const AppliedConfigMark.emptyFallback(),
          );
        } catch (error) {
          commonPrint.log(
            'save applied config mark: ${compactError(error)}',
            logLevel: LogLevel.warning,
          );
        }
      }
    }
  }

  Future<void> _recordApplied({
    required BuiltProfile? realProfile,
    required _SetupInputs? inputs,
    required FutureOr Function()? onUpdated,
  }) async {
    await _loadConfigWarnings();
    globalState.lastConfigMd5 = realProfile?.md5;
    _ref.invalidate(activeRulesProvider);
    globalState.lastConfigCounts =
        realProfile?.counts ?? configCountsOf(const {});
    _appliedInputs = inputs;
    if (realProfile != null) {
      await preferences.saveAppliedConfigMark(
        AppliedConfigMark.valid(realProfile.md5),
      );
    }
    await onUpdated?.call();
  }

  Future<_SetupTaskResult> apply({
    bool force = false,
    bool silence = false,
    Future<void> Function()? preloadInvoke,
    FutureOr Function()? onUpdated,
  }) async {
    final profile = await _refreshCurrentProfile();
    commonPrint.log('setup ===> ${profile?.realLabel}');
    final shouldContinueSetup = await _requestAdmin(
      _ref.read(patchClashConfigProvider).tun.enable,
    );
    if (!shouldContinueSetup) {
      return _SetupTaskResult.needsFreshSession;
    }
    final pushWatch = Stopwatch()..start();
    final session = _core().session;
    final realPatchConfig = effectivePatchConfig(
      _ref.read(patchClashConfigProvider),
      session,
    );
    final networkSetting = _ref.read(networkSettingProvider);
    SetupState? setupState;
    final realProfile = await globalState.safeRun(() async {
      final state = await _ref.read(setupStateProvider(profile?.id).future);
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
      await _patchHostSettings(realPatchConfig, session);
      return _SetupTaskResult.completed;
    }
    // Go answers a config it rejects by running its built-in default, which
    // has no proxies, so until this push succeeds no applied config is known.
    _appliedInputs = null;
    globalState.lastConfigMd5 = null;
    globalState.lastConfigCounts = null;
    await preferences.saveAppliedConfigMark(const AppliedConfigMark.none());
    if (system.isAndroid) {
      await _ref.read(vpnOptionsProvider.future);
      await preferences.saveShareState(_ref.read(sharedStateProvider));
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
            session: session,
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
