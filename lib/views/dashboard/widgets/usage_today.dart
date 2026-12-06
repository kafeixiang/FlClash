import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/providers/usage.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'card.dart';

class UsageTodayCard extends ConsumerWidget {
  const UsageTodayCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.appLocalizations;
    final today = ref.watch(usageTodayProvider);
    final sum = today.hasError ? null : today.value;
    final secondary = AppTextStyle.subheadline
        .of(context)
        .copyWith(color: context.colorScheme.onSurfaceVariant);
    return DashboardCard(
      semanticLabel: l.trafficUsage,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          DashboardCardHeader(
            glyph: AppGlyphs.dataUsage,
            title: l.trafficUsage,
            trailing: [Text(l.usageToday, style: secondary)],
          ),
          if (today.hasError)
            Text(l.error, style: secondary)
          else if (sum != null) ...[
            Text(
              dashboardTraffic(sum.total),
              style: DashboardText.figure(context, AppTextStyle.title2),
            ),
            Text(
              '↓ ${dashboardTraffic(sum.down)}   '
              '↑ ${dashboardTraffic(sum.up)}',
              style: secondary,
            ),
            Text(l.usageProxyShare(_proxyPercent(sum)), style: secondary),
          ],
        ],
      ),
    );
  }
}

int _proxyPercent(UsageSum sum) =>
    sum.total == 0 ? 0 : (sum.proxy * 100 / sum.total).round();
