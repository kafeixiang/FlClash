import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Reads the open connections into the log, after its last poll's samples.
void pollConnections(WidgetRef ref) {
  final log = ref.read(requestsProvider);
  final requestedAt = DateTime.now();
  final open = ref.read(coreStatusProvider) == CoreStatus.connected
      ? ref.read(connectionBookProvider).read()
      : null;
  ref
      .read(requestsProvider.notifier)
      .poll(
        pollTrackerInfos(
          open?.trackers ?? const [],
          log.samples,
          requestedAt,
          generations: log.slotGenerations,
          details: open?.details,
        ),
        requestedAt: requestedAt,
      );
}
