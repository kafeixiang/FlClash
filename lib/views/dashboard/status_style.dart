import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'edit.dart';

/// Turns the status card, which is never removed, to its other style.
class StatusStyleBadge extends ConsumerWidget {
  const StatusStyleBadge({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colorScheme = context.colorScheme;
    final appLocalizations = context.appLocalizations;
    return DashboardEditBadge(
      glyph: AppGlyphs.swap,
      tooltip: appLocalizations.dashboardReplaceCard(appLocalizations.status),
      background: colorScheme.primary,
      foreground: colorScheme.onPrimary,
      onPressed: () => ref
          .read(appSettingProvider.notifier)
          .update(
            (state) => state.copyWith(
              statusCardStyle: switch (state.statusCardStyle) {
                StatusCardStyle.exitAddress => StatusCardStyle.runTime,
                StatusCardStyle.runTime => StatusCardStyle.exitAddress,
              },
            ),
          ),
    );
  }
}
