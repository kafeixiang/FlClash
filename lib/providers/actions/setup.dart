part of '../action.dart';

/// A TUN authorization made this run; with [freshAfter], it holds only for
/// Cores launched after that lifecycle revision.
final class TunGrant {
  final int? freshAfter;

  TunGrant._(this.freshAfter);
}

enum _RunKind {
  start,
  initialize,

  /// Adopts a run the Android service has, config and groups alike.
  resume,
  stop,
  restart,
}

/// Where a request's platform command stands. A stop report only speaks for a command sent.
enum _DispatchPhase { pending, sent, skipped, failed }

class _RunRequest {
  final _RunKind kind;
  var phase = _DispatchPhase.pending;

  /// Completed by whoever began an initializing run, once its outcome and any
  /// rollback are in.
  final ended = Completer<void>();

  _RunRequest(this.kind);

  bool get running => kind != _RunKind.stop;

  bool get initialize => kind == _RunKind.initialize || kind == _RunKind.resume;

  bool get resume => kind == _RunKind.resume;
}

@Riverpod(keepAlive: true)
class SetupAction extends _$SetupAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  late final _runtime = SetupRuntimeTicker(
    onFeedChanged: (feed) =>
        ref.read(commonActionProvider.notifier).setTrafficFeed(feed),
    readRunTime: () => ref.read(runTimeProvider),
    writeRunTime: (value) => ref.read(runTimeProvider.notifier).value = value,
  );
  late final _profileBuilder = _SetupProfileBuilder(() => ref, () => _core);
  late final _applier = _SetupConfigApplier(
    ref: () => ref,
    core: () => _core,
    admit: _admit,
    admitsTun: _admitsTun,
    buildProfile: getProfile,
    recoverMissing: recoverMissingProfile,
  );
  final _setupScheduler = SerialTaskScheduler();
  final _listenerScheduler = SerialTaskScheduler();
  _RunRequest? _latestRunRequest;
  ({int revision, ServiceCommand command})? _lastSent;

  /// What the platform last confirmed; a request that fails before it is sent falls back to it.
  DateTime? _confirmedStart;
  Completer<bool>? _heldStop;
  Future<void>? _initialRun;
  var _resumeOnRestart = false;
  var _exiting = false;
  var _pendingForceApply = false;
  TunGrant? _tunGrant;
  static final _unauthorizedHelper = Object();

  @override
  void build() {
    ref.onDispose(_runtime.stop);
    ref.listen(trafficsProvider, (_, _) => _runtime.tickWithTraffic());
    ref.listen(appVisibleProvider, (_, _) => _syncRuntimeTicker());
    ref.listen(screensSeenProvider, (_, _) => _syncRuntimeTicker());
    ref.listen(
      appSettingProvider.select((state) => state.showTrayTitle),
      (_, _) => _syncRuntimeTicker(),
    );
  }

  /// The clock and the chart move with every sample; the macOS menu bar title,
  /// all a hidden window shows, needs only the samples that change it.
  TrafficFeed get _trafficFeed {
    if (_exiting ||
        _runtime.startTime == null ||
        !ref.read(screensSeenProvider)) {
      return TrafficFeed.off;
    }
    if (ref.read(appVisibleProvider)) {
      return TrafficFeed.everySecond;
    }
    final titled =
        system.isMacOS &&
        !ref.read(safeModeProvider) &&
        ref.read(appSettingProvider).showTrayTitle;
    return titled ? TrafficFeed.changesOnly : TrafficFeed.off;
  }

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

  void _setLocalRunning(bool running) {
    if (!running) {
      debouncer.cancel(FunctionTag.applyProfile);
      _pendingForceApply = false;
    }
    _runtime.setRunning(running, feed: () => _trafficFeed);
  }

  /// Exit closes the window before the Core; a hidden window would otherwise
  /// open a fresh menu bar title watch on a Core that is about to go.
  void endTrafficFeedForExit() {
    _exiting = true;
    _syncRuntimeTicker();
  }

  void _syncRuntimeTicker() {
    _runtime.sync(_trafficFeed);
  }

  @protected
  Future<DateTime?> serviceStartTime() async => service?.getRunTime();

  Future<void> initStatus() async {
    if (_initialRun == null) {
      await _restoreStatus();
    }
    Future<void>? joined;
    while (!identical(joined, _initialRun)) {
      joined = _initialRun;
      await joined;
    }
  }

  Future<void> _restoreStatus() async {
    final startTime = await serviceStartTime();
    final running = startTime?.isBeforeNow ?? false;
    final mark = running ? await preferences.getAppliedConfigMark() : null;
    if (_initialRun != null) {
      return;
    }
    _runtime.restoreStartTime(startTime);
    _confirmedStart = running ? startTime : null;
    if (running) {
      globalState.lastConfigMd5 = mark?.md5;
      await _run(_RunKind.resume);
    } else if (ref.read(appSettingProvider).autoRun) {
      await setRunning(true, initialize: true);
    } else {
      await globalState.safeRun(() => applyProfile(force: true));
    }
  }

  bool get wantsRunning => ref.read(isStartProvider) || _resumeOnRestart;

  /// The lost session gets no stop; work begun for the old run stops counting.
  void onCoreLost() {
    if (_runtime.startTime == null) {
      return;
    }
    _resumeOnRestart = true;
    _latestRunRequest = null;
    _lastSent = null;
    _confirmedStart = null;
    _heldStop?.complete(false);
    _heldStop = null;
    _setLocalRunning(false);
    ref.read(runningVpnOptionsProvider.notifier).value = null;
  }

  void resumeOnRestart() {
    _resumeOnRestart = true;
  }

  Future<bool> setRunning(bool running, {bool initialize = false}) {
    if (running && !initialize && !ref.read(initProvider)) {
      return Future.value(true);
    }
    return _run(
      !running
          ? _RunKind.stop
          : initialize
          ? _RunKind.initialize
          : _RunKind.start,
    );
  }

  Future<bool> _run(_RunKind kind) {
    final request = _beginRun(kind);
    if (request.initialize) {
      return _initialize(request);
    }
    final task = request.running ? _start(request) : _stop(request);
    if (_initialRun != null && !ref.read(initProvider)) {
      _initialRun = task.then<void>((_) {}, onError: (Object _) {});
    }
    return task;
  }

  _RunRequest _beginRun(_RunKind kind) {
    final request = _RunRequest(kind);
    _latestRunRequest = request;
    _resumeOnRestart = false;
    _setLocalRunning(request.running);
    if (request.initialize) {
      _initialRun = request.ended.future;
    }
    return request;
  }

  Future<bool> _initialize(_RunRequest request) async {
    var applied = false;
    try {
      applied = await _settleSetup(
        await _initializeStep(request, force: !request.resume),
      );
    } catch (error) {
      _reportStartFailure(request, error);
    }
    return _endStart(request, applied);
  }

  Future<SetupResult> _initializeStep(
    _RunRequest request, {
    required bool force,
    CoreRestart? restart,
  }) {
    return runSetup(
      force: force,
      preloadInvoke: () => _startCoreRunning(request),
      restart: restart,
    );
  }

  _RunRequest? get _openRun => switch (_latestRunRequest) {
    final run? when run.initialize && !run.ended.isCompleted => run,
    _ => null,
  };

  Future<bool> _start(_RunRequest request) async {
    try {
      await _startCoreRunning(request);
    } catch (_) {
      _rollbackRunning(request);
      rethrow;
    }
    final applied = await inputsApplied();
    if (_isCurrent(request) && !applied) {
      applyProfileDebounce(force: true, silence: true);
    }
    return true;
  }

  void _reportStartFailure(_RunRequest request, Object error) {
    if (_isCurrent(request)) {
      dialogs.showBanner(
        userFacingErrorMessage(error, currentAppLocalizations),
        level: BannerLevel.error,
      );
    }
  }

  Future<bool> _endStart(_RunRequest request, bool applied) async {
    try {
      if (!applied && _isCurrent(request)) {
        await globalState.safeRun(() => setRunning(false));
      }
    } finally {
      request.ended.complete();
    }
    return applied;
  }

  Future<void> _startCoreRunning(_RunRequest request) async {
    try {
      await _setCoreRunning(request);
    } catch (error) {
      if (_isCurrent(request) || !_isUnanswered(error)) {
        rethrow;
      }
    }
  }

  Future<bool> _stop(_RunRequest request) async {
    (Object, StackTrace)? unanswered;
    try {
      await _setCoreRunning(request);
    } catch (error, stackTrace) {
      if (!_isUnanswered(error)) {
        _rollbackRunning(request);
        rethrow;
      }
      unanswered = (error, stackTrace);
    }
    if (!_isCurrent(request)) {
      return true;
    }
    _resetTraffic();
    // A silent Core is gone or hung; running again would proxy traffic to it.
    if (unanswered case (final error, final stackTrace)) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    return true;
  }

  void _resetTraffic() {
    resetCoreTraffic();
    ref.read(trafficsProvider.notifier).clear();
    ref.read(totalTrafficProvider.notifier).value = const Traffic();
  }

  Future<void> _setCoreRunning(_RunRequest request) => _send(
    request.kind,
    stillWanted: () =>
        _isCurrent(request) &&
        !(request.running && ref.read(suspendProvider)) &&
        !ref.read(safeModeProvider),
    dispatch: request,
  );

  /// The one way a listener command goes out. [stillWanted] is asked again once the options are
  /// read, right before the send, because a newer request or an adopted stop may have come since.
  /// Only the send is queued: a start may wait on a consent dialog, and a stop must still reach
  /// the service meanwhile, where it withdraws that dialog.
  Future<void> _send(
    _RunKind kind, {
    required bool Function() stillWanted,
    _RunRequest? dispatch,
  }) async {
    final settling = await _listenerScheduler.run(() async {
      if (!stillWanted()) {
        _markDispatch(dispatch, _DispatchPhase.skipped);
        return null;
      }
      final ServiceCommand command;
      final Future<ServiceRun?> reply;
      try {
        command = switch (kind) {
          _RunKind.stop => const StopService(),
          _RunKind.restart => RestartService(
            await ref.read(vpnOptionsProvider.future),
          ),
          _ => StartService(await ref.read(vpnOptionsProvider.future)),
        };
        if (!stillWanted()) {
          _markDispatch(dispatch, _DispatchPhase.skipped);
          return null;
        }
        reply = sendServiceCommand(command);
      } catch (_) {
        _markDispatch(dispatch, _DispatchPhase.failed);
        rethrow;
      }
      _markDispatch(dispatch, _DispatchPhase.sent);
      final sent = _lastSent?.revision;
      final settling = _settle(
        command,
        reply,
        sent: sent,
        stillWanted: stillWanted,
        dispatch: dispatch,
      );
      // Only the Android service numbers its commands, and it orders them where they arrive.
      if (sent == null) {
        await settling;
      }
      return (settling,);
    });
    await settling?.$1;
  }

  /// Books the reply while [sent] is the last command sent; [stillWanted] only shapes what is shown.
  Future<void> _settle(
    ServiceCommand command,
    Future<ServiceRun?> reply, {
    required int? sent,
    required bool Function() stillWanted,
    _RunRequest? dispatch,
  }) async {
    final ServiceRun? run;
    try {
      run = await reply;
    } catch (error) {
      dispatch?.phase = _DispatchPhase.failed;
      if (_isUnanswered(error) && _lastSent?.revision == sent) {
        ref.read(runningVpnOptionsProvider.notifier).value = null;
      }
      rethrow;
    }
    // A run that did not start answers through its stop report.
    if (_lastSent?.revision != sent ||
        command is RunServiceCommand && run == null) {
      return;
    }
    if (command is RestartService) {
      _resetTraffic();
    }
    _confirmedStart = run?.startedAt;
    ref.read(runningVpnOptionsProvider.notifier).value = run?.options;
    if (run != null &&
        (stillWanted() || _latestRunRequest?.phase == _DispatchPhase.failed)) {
      _showConfirmed();
    }
  }

  /// The service stopped on its own for the command numbered [revision]. While the newest request
  /// is still to be sent the report waits on it: sending supersedes the report, not sending takes it.
  Future<bool> adoptServiceStop(int revision) {
    final owned =
        _lastSent?.revision == revision &&
        _lastSent?.command is RunServiceCommand;
    if (!owned || _heldStop != null) {
      return Future.value(false);
    }
    if (_latestRunRequest?.phase != _DispatchPhase.pending) {
      _adoptStop();
      return Future.value(true);
    }
    final held = Completer<bool>();
    _heldStop = held;
    return held.future;
  }

  void _markDispatch(_RunRequest? request, _DispatchPhase phase) {
    if (request == null) {
      return;
    }
    request.phase = phase;
    final held = _heldStop;
    if (held == null || !_isCurrent(request) || phase == _DispatchPhase.sent) {
      return;
    }
    _heldStop = null;
    _adoptStop();
    held.complete(true);
  }

  // Every way _lastSent changes completes a held report first, so it still owns it here.
  void _adoptStop() {
    _lastSent = null;
    _confirmedStart = null;
    _latestRunRequest = _RunRequest(_RunKind.stop)
      ..phase = _DispatchPhase.skipped;
    _resumeOnRestart = false;
    _setLocalRunning(false);
    ref.read(runningVpnOptionsProvider.notifier).value = null;
    _resetTraffic();
  }

  bool _isUnanswered(Object error) => isUnansweredCoreError(error);

  /// An excluded SSID parks the listener without ending the run.
  void syncSuspend() {
    debouncer.call(FunctionTag.suspend, () async {
      final latest = _latestRunRequest;
      final suspended = ref.read(suspendProvider);
      bool stillWanted() =>
          identical(_latestRunRequest, latest) &&
          ref.read(isStartProvider) &&
          !ref.read(safeModeProvider) &&
          ref.read(suspendProvider) == suspended;
      try {
        await _send(
          suspended ? _RunKind.stop : _RunKind.start,
          stillWanted: stillWanted,
        );
      } catch (error) {
        if (!_isUnanswered(error)) {
          rethrow;
        }
      }
    });
  }

  Future<void> restartVpn() async {
    if (!ref.read(isStartProvider)) {
      return;
    }
    await _run(_RunKind.restart);
  }

  void _rollbackRunning(_RunRequest request) {
    if (_isCurrent(request)) {
      _showConfirmed();
    }
  }

  void _showConfirmed() {
    _runtime.restoreStartTime(_confirmedStart);
    _setLocalRunning(_confirmedStart != null);
  }

  bool _isCurrent(_RunRequest request) => identical(_latestRunRequest, request);

  Future<void> updateConfigDebounce() async {
    ref.read(coreStateSyncProvider).patchScheduled();
    debouncer.call(FunctionTag.updateConfig, updateConfig);
  }

  @protected
  Future<ServiceRun?> sendServiceCommand(ServiceCommand command) {
    final core = _core;
    final sending = core.sendServiceCommand(command);
    if (core.serviceCommandRevision case final revision?) {
      _lastSent = (revision: revision, command: command);
      _heldStop?.complete(false);
      _heldStop = null;
    }
    return sending;
  }

  @protected
  void resetCoreTraffic() {
    _core.api.resetTraffic();
  }

  /// Queued with applies, so one built before it cannot land after it.
  @visibleForTesting
  Future<void> updateConfig() async {
    await globalState.safeRun(() async {
      await _settleSetup(await _setupScheduler.run(_patchConfig));
    });
  }

  Future<SetupResult> _patchConfig() async {
    final DesktopCoreSession? session;
    switch (await _admit(null)) {
      case _Refused(:final result):
        return result;
      case _Admitted(session: final admitted):
        session = admitted;
    }
    final sync = ref.read(coreStateSyncProvider);
    final token = sync.patchStarted();
    final seq = await _core.updateConfig(
      configPatchOf(
        _applier.effectivePatchConfig(
          ref.read(patchClashConfigProvider),
          session,
        ),
        authentication: ref
            .read(networkSettingProvider)
            .authentication
            .credentials,
        hostCredential: ref.read(hostCredentialProvider),
        options: ref.read(coreOptionsProvider),
      ),
      generation: session?.connectionGeneration,
    );
    sync.patched(token, seq);
    return SetupResult.applied;
  }

  @protected
  Duration get minApplyDebounce => const Duration(seconds: 2);

  /// A push held up by a rule-set download or a Core timeout says little
  /// about the load, yet would hold back every apply after it.
  @protected
  Duration get maxApplyDebounce => const Duration(seconds: 10);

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
        microseconds: _applier.lastPushDuration.inMicroseconds.clamp(
          minApplyDebounce.inMicroseconds,
          maxApplyDebounce.inMicroseconds,
        ),
      ),
    );
  }

  void adoptCoreGeneral(GeneralChange change) {
    if (Mode.values.asNameMap()[change.mode] case final mode?
        when mode != ref.read(patchClashConfigProvider).mode) {
      changeMode(mode);
    }
    final mixedPort = change.mixedPort;
    final refusedPort = mixedPort != null && !isUsableMixedPort(mixedPort);
    final keptPort = ref.read(patchClashConfigProvider).mixedPort;
    if (mixedPort != null && !refusedPort && mixedPort != keptPort) {
      commonPrint.log('mixed-port $keptPort -> $mixedPort from the Core');
    }
    ref.read(patchClashConfigProvider.notifier).update((state) {
      final overrides = state.generalOverrideKeys;
      return state.copyWith(
        logLevel:
            LogLevel.values.asNameMap()[change.logLevel] ?? state.logLevel,
        allowLan: change.allowLan ?? state.allowLan,
        mixedPort: refusedPort ? state.mixedPort : mixedPort ?? state.mixedPort,
        findProcessMode: switch (change.findProcessMode) {
          null => state.findProcessMode,
          final name =>
            FindProcessMode.values.asNameMap()[name] ?? FindProcessMode.strict,
        },
        ipv6: overrides.contains(GeneralOverrideKey.ipv6)
            ? change.ipv6 ?? state.ipv6
            : state.ipv6,
        tcpConcurrent: overrides.contains(GeneralOverrideKey.tcpConcurrent)
            ? change.tcpConcurrent ?? state.tcpConcurrent
            : state.tcpConcurrent,
      );
    });
    if (refusedPort) {
      dialogs.showMixedPortReset(mixedPort, keptPort);
      updateConfigDebounce();
    }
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
  Future<bool> inputsApplied() => _applier.inputsApplied();

  // False means building the profile, the config write, or the Core setup
  // step failed; a profile that fails to build is still pushed to the Core
  // as the empty config so it never keeps serving the previous one.
  // authorizeCore failures still throw.
  Future<bool> applyProfile({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    return _settleSetup(
      await runSetup(
        force: force,
        silence: silence,
        preloadInvoke: preloadInvoke,
      ),
    );
  }

  @protected
  Future<SetupResult> runSetup({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
    CoreRestart? restart,
  }) {
    return _setupScheduler.run(() {
      return _applier.apply(
        force: force,
        silence: silence,
        preloadInvoke: preloadInvoke,
        restart: restart,
        onUpdated: () async {
          await ref.read(proxiesActionProvider.notifier).updateGroups();
          await ref.read(providersProvider.notifier).syncProviders();
        },
      );
    });
  }

  /// Out of the setup queue, which the restart's own apply needs.
  Future<bool> _settleSetup(SetupResult result) {
    return switch (result) {
      _Applied() => Future.value(true),
      _Failed() => Future.value(false),
      _FreshSessionNeeded(:final restarted) => restarted,
      _NoSession() => ref.read(coreActionProvider.notifier)._joinRestart(),
    };
  }

  Future<SetupResult> _applyAfterRestart(CoreRestart restart) {
    if (!wantsRunning) {
      return runSetup(force: true, restart: restart);
    }
    final run = _openRun ?? (restart._run = _beginRun(_RunKind.initialize));
    return _initializeStep(run, force: true, restart: restart).catchError((
      Object error,
    ) {
      _reportStartFailure(run, error);
      return SetupResult.failed;
    });
  }

  /// A grant is claimed as it is published: by [restart], or by a restart for
  /// a fresh session when the Core that runs cannot use it.
  Future<_Admission> _admit(CoreRestart? restart) async {
    Future<bool>? restarted;
    await requestAdmin(
      ref.read(patchClashConfigProvider).tun.enable,
      onGrant: (grant) {
        if (_admitsTun(_core.session)) {
          restart?._hold(grant);
        } else {
          restarted = ref
              .read(coreActionProvider.notifier)
              ._restartFor(_core.lifecycleRevision, grant);
        }
      },
    );
    if (restarted case final restarted?) {
      return _Refused(_FreshSessionNeeded(restarted));
    }
    final session = _core.session;
    if (session == null && _core.bindsSessions) {
      return const _Refused(_NoSession());
    }
    return _Admitted(session);
  }

  void _revokeTunGrant(TunGrant grant) {
    if (!identical(grant, _tunGrant)) {
      return;
    }
    _tunGrant = null;
    ref.read(authorizedTunEnableProvider.notifier).value =
        TunAuthorizationState.none;
  }

  /// The one place that decides whether [session] runs the TUN.
  bool _admitsTun(DesktopCoreSession? session) {
    final grant = _tunGrant;
    if (grant == null ||
        session == null ||
        ref.read(authorizedTunEnableProvider) !=
            TunAuthorizationState.authorized ||
        ref.read(tunDisabledThisRunProvider)) {
      return false;
    }
    final fresh = switch (grant.freshAfter) {
      null => true,
      final after => session.launchEpoch > after,
    };
    return fresh &&
        (!helperGrantsTun || session.owner == CoreProcessOwner.helper);
  }

  /// What the next launch needs the Helper for: the grant it is to use, or an
  /// installed Helper not yet asked this run. The session keeps the answer.
  Object? helperDemand() {
    if (!helperGrantsTun ||
        !_tunWanted(ref.read(patchClashConfigProvider).tun.enable)) {
      return null;
    }
    if (ref.read(authorizedTunEnableProvider) ==
        TunAuthorizationState.authorized) {
      return _tunGrant;
    }
    return helperInstalled ? _unauthorizedHelper : null;
  }

  @protected
  bool get helperGrantsTun => system.hasHelperService;

  @protected
  bool get helperInstalled => system.helperServiceInstalled;

  /// A launch that needed the Helper and ran without it fails the TUN
  /// authorization, unless what it needed it for has changed since.
  void _refuseUnprivilegedTun(DesktopCoreSession? session) {
    final demand = session?.helperDemand;
    if (demand == null ||
        session!.owner == CoreProcessOwner.helper ||
        !identical(demand, helperDemand())) {
      return;
    }
    _failTunAuthorization(currentAppLocalizations.tunAuthorizationFailed);
  }

  void _failTunAuthorization(String message) {
    _tunGrant = null;
    ref.read(authorizedTunEnableProvider.notifier).value =
        TunAuthorizationState.none;
    ref.read(tunDisabledThisRunProvider.notifier).value = true;
    dialogs.showBanner(message, level: BannerLevel.error);
  }

  /// With a base, [BuiltProfile.yaml] is only the overlay the Core applies.
  Future<BuiltProfile> getProfile({
    required SetupState setupState,
    required PatchClashConfig patchConfig,
  }) {
    return _profileBuilder.build(
      setupState: setupState,
      patchConfig: patchConfig,
    );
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

  @protected
  Future<AuthorizeCode> authorizeCore() {
    return system.authorizeCore();
  }

  /// Android's TUN comes from VpnService or the root mode, never from the
  /// app's TUN setting, which a desktop backup can still carry there.
  @protected
  bool get tunNeedsAuthorization => system.isDesktop;

  bool _tunWanted(bool enableTun) =>
      enableTun &&
      tunNeedsAuthorization &&
      !ref.read(safeModeProvider) &&
      !ref.read(tunDisabledThisRunProvider);

  @visibleForTesting
  Future<TunGrant?> requestAdmin(
    bool enableTun, {
    void Function(TunGrant grant)? onGrant,
  }) async {
    if (!_tunWanted(enableTun) ||
        ref.read(authorizedTunEnableProvider) != TunAuthorizationState.none) {
      return null;
    }
    final authorizationNotifier = ref.read(
      authorizedTunEnableProvider.notifier,
    );
    authorizationNotifier.value = TunAuthorizationState.unauthorized;

    final AuthorizeCode code;
    try {
      code = await authorizeCore();
    } catch (_) {
      authorizationNotifier.value = TunAuthorizationState.none;
      rethrow;
    }

    switch (code) {
      case AuthorizeCode.success || AuthorizeCode.none:
        final grant = TunGrant._(
          code == AuthorizeCode.success ? _core.lifecycleRevision : null,
        );
        _tunGrant = grant;
        authorizationNotifier.value = TunAuthorizationState.authorized;
        onGrant?.call(grant);
        return grant;
      case AuthorizeCode.error || AuthorizeCode.insecureInstallDir:
        _failTunAuthorization(
          code == AuthorizeCode.insecureInstallDir
              ? currentAppLocalizations.helperInsecureDirTip
              : currentAppLocalizations.tunAuthorizationFailed,
        );
        return null;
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
}
