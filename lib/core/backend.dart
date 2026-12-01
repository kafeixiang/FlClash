import 'dart:async';

import 'api/core_api.dart';
import 'desktop/model.dart';

abstract class CoreBackend {
  CoreApi get api;

  Stream<String> get crashes => const Stream.empty();

  /// The newest lifecycle revision issued so far.
  int get lifecycleRevision;

  /// The desktop session the Core runs in, null on Android or while none runs.
  DesktopCoreSession? get session => null;

  /// Asked at each desktop launch: whether it must run under the Helper.
  bool Function() needsHelper = _never;

  static bool _never() => false;

  Future<CoreLifecycleResult> start();

  /// With [since], a stop or close issued after that revision supersedes it.
  Future<CoreLifecycleResult> restart({int? since});

  Future<CoreLifecycleResult> stop();

  Future<CoreLifecycleResult> close();
}

abstract interface class ListenerBackend {
  Future<void> startListener();

  Future<void> stopListener();
}
