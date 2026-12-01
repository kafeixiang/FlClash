part of '../action.dart';

@Riverpod(keepAlive: true)
class CoreAction extends _$CoreAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  _RestartRequest? _restart;

  @override
  void build() {}

  void _askHelperDemand() {
    _core.needsHelper = ref.read(setupActionProvider.notifier)._tunNeedsHelper;
  }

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
    _askHelperDemand();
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
    ref.read(setupActionProvider.notifier)._refuseUnprivilegedTun();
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
  Future<bool> restartCore() {
    final since = _core.lifecycleRevision;
    final running = _restart;
    if (running != null) {
      running.join(_RestartPending.reapply, since: since);
      return running.done.future;
    }
    final request = _RestartRequest(since: since);
    _restart = request;
    unawaited(_runRestartWorker(request));
    return request.done.future;
  }

  /// A grant made after the last restart was issued needs one more.
  Future<void> _runRestartWorker(_RestartRequest request) async {
    final setup = ref.read(setupActionProvider.notifier);
    var succeeded = false;
    try {
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
      request.grant = await setup._authorizeTunBeforeRestart();
      _askHelperDemand();
      var restartedAt = -1;
      for (
        var pending = request.takePending();
        pending != null;
        pending = request.takePending()
      ) {
        if (pending == _RestartPending.freshSession) {
          ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
          final result = await restartLifecycle(since: request.since);
          if (!await _applyLifecycleResult(result, statusFirst: true)) {
            succeeded = false;
            break;
          }
          restartedAt = result.revision;
        }
        succeeded = await setup._applyAfterRestart(request);
        if (setup._grantMadeSince(restartedAt) case final grant?) {
          request.grant = grant;
          request.join(_RestartPending.freshSession);
        }
      }
      _finish(request, setup, succeeded);
      request.done.complete(succeeded);
    } catch (error, stackTrace) {
      _finish(request, setup, false);
      _markStopped(error);
      request.done.completeError(error, stackTrace);
    }
  }

  void _finish(_RestartRequest request, SetupAction setup, bool succeeded) {
    _restart = null;
    if (!succeeded) {
      setup._revokeTunGrant(request.grant);
    }
  }
}

enum _RestartPending { reapply, freshSession }

final class _RestartRequest {
  final done = Completer<bool>();
  _RestartPending? _pending = _RestartPending.freshSession;
  _TunGrant? grant;
  int since;

  _RestartRequest({required this.since});

  void join(_RestartPending pending, {int? since}) {
    if (_pending != _RestartPending.freshSession) {
      _pending = pending;
    }
    if (since != null) {
      this.since = since;
    }
  }

  _RestartPending? takePending() {
    final pending = _pending;
    _pending = null;
    return pending;
  }
}
