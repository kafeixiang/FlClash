part of '../action.dart';

@Riverpod(keepAlive: true)
class CoreAction extends _$CoreAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  _RestartRequest? _restart;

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
  Future<bool> restartCore() {
    if (_restart case final running?) {
      running.reapply();
      return running.done.future;
    }
    return _runRestart(_RestartRequest(freshSince: _core.lifecycleRevision));
  }

  Future<bool> _restartFor(_FreshSessionNeeded handoff) {
    if (_restart case final running?) {
      running.renew(handoff.since, handoff.grant);
      return running.done.future;
    }
    return _runRestart(
      _RestartRequest(freshSince: handoff.since)..hold(handoff.grant),
    );
  }

  Future<bool> _joinRestart() {
    if (_restart case final running?) {
      running.reapply();
      return running.done.future;
    }
    return Future.value(false);
  }

  Future<bool> _runRestart(_RestartRequest request) {
    _restart = request;
    unawaited(_work(request));
    return request.done.future;
  }

  Future<void> _work(_RestartRequest request) async {
    final setup = ref.read(setupActionProvider.notifier);
    var succeeded = false;
    try {
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
      request.hold(
        await setup.requestAdmin(ref.read(patchClashConfigProvider).tun.enable),
      );
      for (var step = request.take(); step != null; step = request.take()) {
        if (step.freshSince case final since?) {
          ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
          final result = await restartLifecycle(since: since);
          if (!await _applyLifecycleResult(result, statusFirst: true)) {
            succeeded = false;
            break;
          }
        }
        final result = await setup._applyAfterRestart();
        if (result case _FreshSessionNeeded(:final since, :final grant)) {
          request.renew(since, grant);
        }
        succeeded = result is _Applied;
      }
    } catch (error, stackTrace) {
      _finish(request, setup, false);
      _markStopped(error);
      request.done.completeError(error, stackTrace);
      return;
    }
    _finish(request, setup, succeeded);
    request.done.complete(succeeded);
  }

  /// A restart that does not succeed takes back the grants it was for.
  void _finish(_RestartRequest request, SetupAction setup, bool succeeded) {
    _restart = null;
    if (!succeeded) {
      request._grants.forEach(setup._revokeTunGrant);
    }
  }
}

final class _RestartRequest {
  final done = Completer<bool>();
  final _grants = <TunGrant>[];
  var _pending = true;
  int? _freshSince;

  _RestartRequest({required int freshSince}) : _freshSince = freshSince;

  void hold(TunGrant? grant) {
    if (grant != null) {
      _grants.add(grant);
    }
  }

  void reapply() => _pending = true;

  /// A fresh session asked for at [since]; merged with one already pending,
  /// the later ask stands.
  void renew(int since, TunGrant grant) {
    _pending = true;
    final held = _freshSince;
    _freshSince = held != null && held > since ? held : since;
    hold(grant);
  }

  ({int? freshSince})? take() {
    if (!_pending) {
      return null;
    }
    final step = (freshSince: _freshSince);
    _pending = false;
    _freshSince = null;
    return step;
  }
}
