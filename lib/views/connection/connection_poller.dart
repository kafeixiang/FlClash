import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Reads the open connections into the log, after its last poll's samples.
class ConnectionPoller {
  var _reads = 0;
  var _shownRead = 0;

  Future<void> read(
    WidgetRef ref, {
    required Future<List<TrackerInfo>> Function()? reader,
    required bool Function() mounted,
  }) async {
    final read = ++_reads;
    final log = ref.read(requestsProvider);
    final lineage = log.lineage;
    final requestedAt = DateTime.now();
    try {
      final open = reader != null
          ? (trackers: await reader(), details: null)
          : ref.read(coreStatusProvider) == CoreStatus.connected
          ? ref.read(connectionBookProvider).read()
          : (trackers: const <TrackerInfo>[], details: null);
      final polled = pollTrackerInfos(
        open.trackers,
        log.samples,
        DateTime.now(),
        generations: log.slotGenerations,
        details: open.details,
      );
      // A refresh after closing a connection can overlap a poll.
      if (read < _shownRead ||
          !mounted() ||
          !ref
              .read(requestsProvider.notifier)
              .poll(polled, requestedAt: requestedAt, lineage: lineage)) {
        return;
      }
      _shownRead = read;
    } catch (error) {
      commonPrint.log(
        'updateConnections error: $error',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }
}
