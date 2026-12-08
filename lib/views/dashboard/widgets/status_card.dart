import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'current_outbound.dart';
import 'run_status.dart';

/// The status card in the style picked in the dashboard's edit mode.
class StatusCard extends ConsumerWidget {
  const StatusCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final style = ref.watch(
      appSettingProvider.select((state) => state.statusCardStyle),
    );
    return switch (style) {
      StatusCardStyle.exitAddress => const CurrentOutboundCard(),
      StatusCardStyle.runTime => const RunStatusCard(),
    };
  }
}
