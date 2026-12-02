import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';

import 'helper_client.dart';
import 'model.dart';
import 'process_probe.dart';

typedef CoreProcessStarter =
    Future<Process> Function(String executable, List<String> arguments);

abstract interface class CoreProcessLauncher {
  Future<CoreProcessLease> start({
    required String sessionId,
    required String address,
  });
}

abstract interface class DesktopCoreLauncherResolver {
  /// For a launch with a [helperDemand], a Helper that is still starting is
  /// waited for.
  Future<CoreProcessLauncher> resolve({required Object? helperDemand});
}

final class DirectCoreLauncher implements CoreProcessLauncher {
  final CoreProcessStarter _startProcess;
  final String corePath;

  DirectCoreLauncher({CoreProcessStarter? startProcess, String? corePath})
    : _startProcess = startProcess ?? Process.start,
      corePath = corePath ?? appPath.corePath;

  @override
  Future<CoreProcessLease> start({
    required String sessionId,
    required String address,
  }) async {
    final process = await _startProcess(corePath, [address]);
    process.stdout.listen((_) {});
    process.stderr.listen((data) {
      final error = utf8.decode(data);
      if (error.isNotEmpty) {
        commonPrint.log(error, logLevel: LogLevel.warning);
      }
    });
    await _handSessionToken(process, sessionId);
    return DirectCoreLease(sessionId: sessionId, process: process);
  }
}

Future<void> _handSessionToken(Process process, String sessionId) async {
  final stdin = process.stdin;
  unawaited(stdin.done.catchError((Object _) {}));
  try {
    stdin.writeln(sessionId);
    await stdin.close();
  } catch (_) {
    // A Core that exited before reading it is reported by its exit.
  }
}

final class DirectCoreLease implements CoreProcessLease {
  @override
  final String sessionId;

  final Process _process;
  Future<CoreProcessStopResult>? _stopOperation;
  var _stopRequested = false;

  DirectCoreLease({required this.sessionId, required Process process})
    : _process = process {
    unawaited(process.exitCode.then(_onExit));
  }

  void _onExit(int code) {
    if (_stopRequested) {
      return;
    }
    commonPrint.log(
      'Core ${_process.pid} exited on its own with code $code',
      logLevel: LogLevel.warning,
    );
  }

  @override
  CoreProcessOwner get owner => CoreProcessOwner.direct;

  @override
  int get pid => _process.pid;

  @override
  Future<CoreProcessStopResult> stop(Duration timeout) {
    _stopRequested = true;
    final stopOperation = _stopOperation;
    if (stopOperation != null) {
      return stopOperation;
    }
    final nextOperation = _stop(timeout).then((result) {
      if (!result.exitConfirmed) {
        _stopOperation = null;
      }
      return result;
    });
    _stopOperation = nextOperation;
    return nextOperation;
  }

  Future<CoreProcessStopResult> _stop(Duration timeout) async {
    final stopped = _process.kill();
    try {
      await _process.exitCode.timeout(timeout);
      return CoreProcessStopResult(stopped: stopped, exitConfirmed: true);
    } on TimeoutException {
      return CoreProcessStopResult(stopped: stopped, exitConfirmed: false);
    }
  }
}

const _noCleanupHelperStartErrors = {'coreStartInProgress', 'startCancelled'};

final class UnconfirmedCoreLaunchException implements Exception {
  final CoreProcessCleanup leftover;
  final Object cause;
  final StackTrace causeStackTrace;

  const UnconfirmedCoreLaunchException({
    required this.leftover,
    required this.cause,
    required this.causeStackTrace,
  });

  @override
  String toString() => 'UnconfirmedCoreLaunchException($cause)';
}

final class HelperLauncher implements CoreProcessLauncher {
  final HelperClient client;
  final ProcessLivenessProbe livenessProbe;

  const HelperLauncher(this.client, {this.livenessProbe = isProcessAlive});

  @override
  Future<CoreProcessLease> start({
    required String sessionId,
    required String address,
  }) async {
    try {
      final response = await client.start(
        address: address,
        sessionId: sessionId,
      );
      return HelperCoreLease(
        sessionId: response.sessionId,
        pid: response.pid,
        client: client,
        livenessProbe: livenessProbe,
      );
    } catch (error, stackTrace) {
      if (error is HelperException &&
          (_noCleanupHelperStartErrors.contains(error.code) ||
              error.transport != HelperTransportOutcome.uncertain)) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      try {
        await client.stop(sessionId);
      } catch (releaseError) {
        commonPrint.log(
          'Failed to release the Helper session after a start failure: '
          '${compactError(releaseError)}',
          logLevel: LogLevel.warning,
        );
        if (releaseError is HelperException &&
            releaseError.transport == HelperTransportOutcome.refused) {
          Error.throwWithStackTrace(error, stackTrace);
        }
        throw UnconfirmedCoreLaunchException(
          leftover: UnconfirmedHelperSession(
            sessionId: sessionId,
            client: client,
          ),
          cause: error,
          causeStackTrace: stackTrace,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }
}

// The Helper reports these codes before it spawns a Core, and /start releases
// the previously managed Core first, so no Helper-managed Core is left behind
// and a direct launch is safe to retry.
const _preSpawnHelperErrors = {'coreVerificationFailed', 'processLaunchFailed'};

final class FallbackCoreLauncher implements CoreProcessLauncher {
  final CoreProcessLauncher primary;
  final CoreProcessLauncher fallback;

  const FallbackCoreLauncher({required this.primary, required this.fallback});

  @override
  Future<CoreProcessLease> start({
    required String sessionId,
    required String address,
  }) async {
    try {
      return await primary.start(sessionId: sessionId, address: address);
    } on HelperException catch (error) {
      if (!_preSpawnHelperErrors.contains(error.code)) rethrow;
      commonPrint.log(
        'Helper could not start the Core ($error); '
        'falling back to direct Core',
        logLevel: LogLevel.warning,
      );
      return fallback.start(sessionId: sessionId, address: address);
    }
  }
}

typedef HelperReadinessProbe = Future<HelperReadiness> Function();

final class HelperLauncherResolver implements DesktopCoreLauncherResolver {
  final bool hasHelper;
  final CoreProcessLauncher directLauncher;
  final CoreProcessLauncher helperLauncher;
  final HelperReadinessProbe helperReady;

  /// Waits, within its own deadline, for a Helper that is still starting.
  final Future<bool> Function() awaitHelper;

  const HelperLauncherResolver({
    required this.hasHelper,
    required this.directLauncher,
    required this.helperLauncher,
    required this.helperReady,
    required this.awaitHelper,
  });

  @override
  Future<CoreProcessLauncher> resolve({required Object? helperDemand}) async {
    if (!hasHelper) return directLauncher;
    final ready = helperDemand != null
        ? await awaitHelper()
        : await helperReady() == HelperReadiness.ready;
    if (ready) {
      return FallbackCoreLauncher(
        primary: helperLauncher,
        fallback: directLauncher,
      );
    }
    return directLauncher;
  }
}

abstract base class _HelperSessionCleanup implements CoreProcessCleanup {
  @override
  final String sessionId;

  final HelperClient _client;
  Future<CoreProcessStopResult>? _stopOperation;

  _HelperSessionCleanup({required this.sessionId, required HelperClient client})
    : _client = client;

  @override
  CoreProcessOwner get owner => CoreProcessOwner.helper;

  @override
  Future<CoreProcessStopResult> stop(Duration timeout) {
    final stopOperation = _stopOperation;
    if (stopOperation != null) {
      return stopOperation;
    }
    final nextOperation = _stop().onError((
      Object error,
      StackTrace stackTrace,
    ) {
      _stopOperation = null;
      Error.throwWithStackTrace(error, stackTrace);
    });
    _stopOperation = nextOperation;
    return nextOperation;
  }

  Future<CoreProcessStopResult> _stop() async {
    final HelperStopResponse response;
    try {
      response = await _client.stop(sessionId);
    } on HelperException catch (error) {
      if (!await _confirmExitAfterStopError(error)) {
        rethrow;
      }
      return const CoreProcessStopResult(stopped: false, exitConfirmed: true);
    }
    return CoreProcessStopResult(
      stopped: response.stopped,
      exitConfirmed: true,
    );
  }

  Future<bool> _confirmExitAfterStopError(HelperException error);
}

final class HelperCoreLease extends _HelperSessionCleanup
    implements CoreProcessLease {
  @override
  final int pid;

  final ProcessLivenessProbe _livenessProbe;

  HelperCoreLease({
    required super.sessionId,
    required this.pid,
    required super.client,
    ProcessLivenessProbe livenessProbe = isProcessAlive,
  }) : _livenessProbe = livenessProbe;

  // A dead Helper takes its Core with it; the OS is then the only witness.
  @override
  Future<bool> _confirmExitAfterStopError(HelperException error) async {
    if (error.code != 'transportError' || await _livenessProbe(pid)) {
      return false;
    }
    commonPrint.log(
      'Helper is unreachable and Core $pid has already exited; '
      'its session is released',
      logLevel: LogLevel.warning,
    );
    return true;
  }
}

final class UnconfirmedHelperSession extends _HelperSessionCleanup {
  UnconfirmedHelperSession({required super.sessionId, required super.client});

  @override
  int? get pid => null;

  @override
  Future<bool> _confirmExitAfterStopError(HelperException error) async {
    if (error.transport != HelperTransportOutcome.refused) {
      return false;
    }
    commonPrint.log(
      'Helper refused stop for an unconfirmed session; releasing leftover',
      logLevel: LogLevel.warning,
    );
    return true;
  }
}
