import 'dart:async';
import 'dart:typed_data';

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Reads the open connections into the log, after its last poll's samples.
void pollConnections(WidgetRef ref) {
  if (ref.read(coreStatusProvider) != CoreStatus.connected) {
    ref
        .read(requestsProvider.notifier)
        .poll(const [], Int64List(0), DateTime.now());
    return;
  }
  unawaited(() async {
    try {
      final trackers = await ref
          .read(coreHandlerProvider)
          .getConnectionsWith((list) => list);
      if (ref.context.mounted) {
        ref
            .read(requestsProvider.notifier)
            .poll(trackers, Int64List(0), DateTime.now());
      }
    } catch (_) {}
  }());
}
