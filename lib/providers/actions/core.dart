part of '../action.dart';

@Riverpod(keepAlive: true)
class CoreAction extends _$CoreAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  CoreRestart? _restart;

  @override
  void build() {}

  Future<void> initCore() async {
    final isInit =
        (await _core.api.engineStatus()).state != EngineState.created;
    await _loadCapabilities();

    final version = ref.read(versionProvider);
    if (!isInit) {
      await _core.init(version);
    } else {
      await ref.read(proxiesActionProvider.notifier).updateGroups();
      await ref.read(providersProvider.notifier).syncProviders();
    }
  }

  Future<void> _loadCapabilities() async {
    try {
      final capabilities = await _core.api.getCapabilities();
      ref.read(coreCapabilitiesStateProvider.notifier).value = capabilities;
    } catch (error) {
      commonPrint.log(
        'core capabilities unavailable: ${compactError(error)}',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  Future<void> startCore() async {
    ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
    try {
      final result = await startLifecycle();
      await _applyLifecycleResult(result);
    } catch (error) {
      _markStopped(error);
      dialogs.showBanner(
        ref.read(coreStopReasonProvider) ?? '',
        level: BannerLevel.error,
      );
    }
  }

  void _markStopped(Object error) {
    ref.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
    final reason = userFacingErrorMessage(error, currentAppLocalizations);
    ref.read(coreStopReasonProvider.notifier).value = reason.isEmpty
        ? null
        : reason;
  }

  @protected
  Future<CoreLifecycleResult> startLifecycle() {
    return _core.start();
  }

  @protected
  Future<CoreLifecycleResult> restartLifecycle({int? since}) {
    return _core.restart(since: since);
  }

  // Nothing in lib/ calls CoreController.stop(); only close() (app exit)
  // supersedes a start/restart. statusFirst lets _onCrash catch a crash
  // during initCore itself (it early-returns unless status is connected).
  Future<bool> _applyLifecycleResult(
    CoreLifecycleResult result, {
    bool statusFirst = false,
  }) async {
    if (result.outcome == CoreLifecycleOutcome.superseded) {
      return false;
    }
    ref
        .read(setupActionProvider.notifier)
        ._refuseUnprivilegedTun(result.session);
    if (statusFirst) {
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      await initCore();
    } else {
      await initCore();
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    }
    if (ref.read(patchClashConfigProvider).mitm.enable) {
      unawaited(ref.read(mitmTrustStateProvider.notifier).refresh());
    }
    return true;
  }

  Future<void> closeConnection(int id) async {
    await _core.api.closeConnections(ids: [id]);
  }

  Future<void> closeConnections() async {
    await _core.api.closeConnections();
  }

  Future<void> reportNetworkChange() async {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) {
      return;
    }
    try {
      await _core.api.updateNetwork(interfaceChanged: true);
    } catch (error) {
      commonPrint.log(
        'reportNetworkChange error: $error',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  Future<void> forceGc() async {
    await _core.api.releaseMemory();
  }

  Future<void> crash() async {
    await _core.api.debugCrash();
  }

  /// Completes with the final outcome of the restart this call joined.
  Future<bool> restartCore() =>
      _joinRunning() ?? _runRestart(CoreRestart._(_core.lifecycleRevision));

  Future<bool> _joinRestart() => _joinRunning() ?? Future.value(false);

  Future<bool>? _joinRunning() {
    final running = _restart;
    running?._ask(const _Reapply());
    return running?._done.future;
  }

  Future<bool> _restartFor(int since, TunGrant grant) {
    final running = _restart;
    if (running == null) {
      return _runRestart(CoreRestart._(since).._hold(grant));
    }
    running
      .._ask(_Fresh(since))
      .._hold(grant);
    return running._done.future;
  }

  Future<bool> _runRestart(CoreRestart request) {
    _restart = request;
    unawaited(_work(request));
    return request._done.future;
  }

  Future<void> _work(CoreRestart request) async {
    final setup = ref.read(setupActionProvider.notifier);
    var succeeded = false;
    try {
      await setup.requestAdmin(
        ref.read(patchClashConfigProvider).tun.enable,
        onGrant: request._hold,
      );
      for (var step = request._take(); step is! _Idle; step = request._take()) {
        if (step case _Fresh(:final since)) {
          ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
          final result = await restartLifecycle(since: since);
          if (!await _applyLifecycleResult(result, statusFirst: true)) {
            succeeded = false;
            break;
          }
        }
        succeeded = await setup._applyAfterRestart(request) is _Applied;
      }
    } catch (error, stackTrace) {
      await _finish(request, setup, false);
      _markStopped(error);
      request._done.completeError(error, stackTrace);
      return;
    }
    await _finish(request, setup, succeeded);
    request._done.complete(succeeded);
  }

  /// A restart that does not succeed takes back the grants it held and ends
  /// the run it began, before anyone hears of it.
  Future<void> _finish(
    CoreRestart request,
    SetupAction setup,
    bool succeeded,
  ) async {
    _restart = null;
    if (!succeeded) {
      request._grants.forEach(setup._revokeTunGrant);
    }
    if (request._run case final run?) {
      await setup._endStart(run, succeeded);
    }
  }
}

sealed class _RestartStep {
  const _RestartStep();
}

final class _Idle extends _RestartStep {
  const _Idle();
}

final class _Reapply extends _RestartStep {
  const _Reapply();
}

final class _Fresh extends _RestartStep {
  final int since;

  const _Fresh(this.since);
}

final class CoreRestart {
  final _done = Completer<bool>();
  final _grants = <TunGrant>[];
  _RestartStep _pending;
  _RunRequest? _run;

  CoreRestart._(int freshSince) : _pending = _Fresh(freshSince);

  void _hold(TunGrant grant) => _grants.add(grant);

  /// A fresh session outranks a reapply; of two, the later ask stands.
  void _ask(_RestartStep step) {
    _pending = switch ((_pending, step)) {
      (_Fresh(since: final held), _Fresh(:final since)) => _Fresh(
        since > held ? since : held,
      ),
      (_Fresh(), _) => _pending,
      _ => step,
    };
  }

  _RestartStep _take() {
    final step = _pending;
    _pending = const _Idle();
    return step;
  }
}
