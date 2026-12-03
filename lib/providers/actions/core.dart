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
  Future<CoreLifecycleResult> restartLifecycle() {
    return _core.restart();
  }

  // statusFirst lets _onCrash catch a crash during initCore itself.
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
  Future<bool> restartCore() => _joinRunning() ?? _runRestart(CoreRestart._());

  Future<bool> _joinRestart() => _joinRunning() ?? Future.value(false);

  Future<bool>? _joinRunning() {
    final running = _restart;
    running?._ask(_RestartStep.reapply);
    return running?._done.future;
  }

  Future<bool> _restartFor(TunGrant grant) {
    final running = _restart;
    if (running == null) {
      return _runRestart(CoreRestart._().._hold(grant));
    }
    running
      .._ask(_RestartStep.fresh)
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
      for (
        var step = request._take();
        step != _RestartStep.idle;
        step = request._take()
      ) {
        if (step == _RestartStep.fresh) {
          ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
          final result = await restartLifecycle();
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
    if (request._grant case final grant? when !succeeded) {
      setup._revokeTunGrant(grant);
    }
    if (request._run case final run?) {
      await setup._endStart(run, succeeded);
    }
  }
}

enum _RestartStep { idle, reapply, fresh }

final class CoreRestart {
  final _done = Completer<bool>();
  TunGrant? _grant;
  _RestartStep _pending = _RestartStep.fresh;
  _RunRequest? _run;

  CoreRestart._();

  void _hold(TunGrant grant) => _grant = grant;

  void _ask(_RestartStep step) {
    if (_pending != _RestartStep.fresh) {
      _pending = step;
    }
  }

  _RestartStep _take() {
    final step = _pending;
    _pending = _RestartStep.idle;
    return step;
  }
}
