import 'dart:math' as math;

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/usage.dart';
import 'package:fl_clash/features/usage/usage_period.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart' show DateFormat;

String usageRangeTitle(BuildContext context, UsageRange range) {
  final l = context.appLocalizations;
  final named = switch ((range.period, range.offset)) {
    (UsagePeriod.day, 0) => l.usageToday,
    (UsagePeriod.day, 1) => l.usageYesterday,
    (UsagePeriod.week, 0) => l.usageThisWeek,
    (UsagePeriod.week, 1) => l.usageLastWeek,
    (UsagePeriod.month, 0) => l.usageThisMonth,
    (UsagePeriod.month, 1) => l.usageLastMonth,
    _ => null,
  };
  return named ?? usageRangeDates(context, range);
}

String usageRangeDates(BuildContext context, UsageRange range) {
  final locale = Localizations.localeOf(context).toString();
  final day = DateFormat.MMMd(locale);
  return switch (range.period) {
    UsagePeriod.day =>
      '${day.format(range.first)} '
          '${DateFormat.E(locale).format(range.first)}',
    UsagePeriod.week =>
      '${day.format(range.first)} – ${day.format(range.last)}',
    UsagePeriod.month => DateFormat.yMMM(locale).format(range.first),
  };
}

String usageBarName(BuildContext context, UsageRange range, int index) {
  final locale = Localizations.localeOf(context).toString();
  final date = range.dateOfBar(index);
  final day = DateFormat.MMMd(locale).format(date);
  return range.period == UsagePeriod.day
      ? '$day $index:00 – ${index + 1}:00'
      : '$day ${DateFormat.E(locale).format(date)}';
}

/// The totals, the proxied share and one stacked bar for each hour or day.
class UsageSummary extends StatelessWidget {
  const UsageSummary({
    super.key,
    required this.range,
    required this.bars,
    required this.selected,
    required this.onSelect,
    required this.onOlder,
    required this.onNewer,
  });

  final UsageRange range;
  final List<UsageSum> bars;
  final int? selected;
  final ValueChanged<int?> onSelect;
  final VoidCallback onOlder;
  final VoidCallback? onNewer;

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final colors = DashboardColors.of(context);
    final primary = context.colorScheme.primary;
    final selected = this.selected;
    final sum = selected != null && selected < bars.length
        ? bars[selected]
        : bars.fold(const UsageSum(), (total, bar) => total + bar);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
      decoration: ShapeDecoration(
        color: colors.card,
        shape: AppShape.all(AppCorner.xl),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Header(
            range: range,
            selected: selected,
            onOlder: onOlder,
            onNewer: onNewer,
          ),
          const SizedBox(height: 10),
          _Totals(sum: sum),
          const SizedBox(height: 14),
          _Chart(
            range: range,
            bars: bars,
            selected: selected,
            onSelect: onSelect,
          ),
          const SizedBox(height: 14),
          Row(
            spacing: 10,
            children: [
              _Share(label: l.usageProxy, value: sum.proxy, dot: primary),
              _Share(label: l.direct, value: sum.direct, dot: colors.series2),
            ],
          ),
        ],
      ),
    );
  }
}

TextStyle _secondary(BuildContext context) => AppTextStyle.footnote
    .of(context)
    .toTabular
    .copyWith(color: context.colorScheme.onSurfaceVariant);

class _Header extends StatelessWidget {
  const _Header({
    required this.range,
    required this.selected,
    required this.onOlder,
    required this.onNewer,
  });

  final UsageRange range;
  final int? selected;
  final VoidCallback onOlder;
  final VoidCallback? onNewer;

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final selected = this.selected;
    final title = usageRangeTitle(context, range);
    return Row(
      spacing: 8,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                selected == null
                    ? title
                    : usageBarName(context, range, selected),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTextStyle.headline.of(context),
              ),
              Text(
                selected == null ? usageRangeDates(context, range) : title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _secondary(context),
              ),
            ],
          ),
        ),
        IconButton(
          tooltip: l.usagePrevious,
          onPressed: onOlder,
          icon: const GlyphIcon(AppGlyphs.chevronBack),
        ),
        IconButton(
          tooltip: l.usageNext,
          onPressed: onNewer,
          icon: const GlyphIcon(AppGlyphs.chevronForward),
        ),
      ],
    );
  }
}

class _Totals extends StatelessWidget {
  const _Totals({required this.sum});

  final UsageSum sum;

  @override
  Widget build(BuildContext context) {
    final share = sum.total == 0 ? 0.0 : sum.proxy / sum.total;
    final percent = (share * 100).round();
    return Row(
      spacing: 16,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                dashboardTraffic(sum.total),
                style: DashboardText.figure(context, AppTextStyle.largeTitle),
              ),
              Text(
                '↓ ${dashboardTraffic(sum.down)}   '
                '↑ ${dashboardTraffic(sum.up)}',
                style: _secondary(context),
              ),
            ],
          ),
        ),
        Semantics(
          label: context.appLocalizations.usageProxyShare(percent),
          child: SizedBox.square(
            dimension: 68,
            child: CustomPaint(
              painter: UsageRingPainter(
                share: share,
                active: context.colorScheme.primary,
                track: DashboardColors.of(context).series2,
              ),
              child: Center(
                child: Text(
                  '$percent%',
                  style: AppTextStyle.subheadline
                      .of(context, emphasized: true)
                      .toTabular,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _Chart extends StatelessWidget {
  const _Chart({
    required this.range,
    required this.bars,
    required this.selected,
    required this.onSelect,
  });

  static const _height = 132.0;

  final UsageRange range;
  final List<UsageSum> bars;
  final int? selected;
  final ValueChanged<int?> onSelect;

  @override
  Widget build(BuildContext context) {
    final peak = bars.fold(0, (value, bar) => math.max(value, bar.total));
    final spacing = range.period == UsagePeriod.week ? 14.0 : 3.0;
    final direct = DashboardColors.of(context).series2;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          dashboardTraffic(peak),
          style: AppTextStyle.caption2
              .of(context)
              .copyWith(color: context.colorScheme.onSurfaceVariant),
        ),
        SizedBox(
          height: _height,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: spacing,
            children: [
              for (final (index, bar) in bars.indexed)
                Expanded(
                  child: Semantics(
                    button: bar.total > 0,
                    selected: index == selected,
                    label:
                        '${usageBarName(context, range, index)}, '
                        '${dashboardTraffic(bar.total)}',
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: bar.total == 0
                          ? null
                          : () => onSelect(index == selected ? null : index),
                      child: Opacity(
                        opacity: selected == null || selected == index
                            ? 1
                            : 0.35,
                        child: _Bar(
                          sum: bar,
                          peak: peak,
                          height: _height,
                          direct: direct,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        Row(
          spacing: spacing,
          children: [
            for (var index = 0; index < bars.length; index++)
              Expanded(
                child: _AxisLabel(range: range, index: index),
              ),
          ],
        ),
      ],
    );
  }
}

class _Bar extends StatelessWidget {
  const _Bar({
    required this.sum,
    required this.peak,
    required this.height,
    required this.direct,
  });

  final UsageSum sum;
  final int peak;
  final double height;
  final Color direct;

  @override
  Widget build(BuildContext context) {
    final total = sum.total == 0
        ? 0.0
        : math.max(3.0, height * sum.total / peak);
    final proxy = sum.proxy == 0
        ? 0.0
        : math.min(total, math.max(2.0, total * sum.proxy / sum.total));
    return Align(
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 28),
        child: ClipRSuperellipse(
          borderRadius: AppRadius.all(AppCorner.xs),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ColoredBox(
                color: direct,
                child: SizedBox(height: total - proxy),
              ),
              ColoredBox(
                color: context.colorScheme.primary,
                child: SizedBox(height: proxy),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AxisLabel extends StatelessWidget {
  const _AxisLabel({required this.range, required this.index});

  final UsageRange range;
  final int index;

  @override
  Widget build(BuildContext context) {
    final text = switch (range.period) {
      UsagePeriod.day => index % 6 == 0 ? '$index' : '',
      UsagePeriod.week => DateFormat.E(
        Localizations.localeOf(context).toString(),
      ).format(range.dateOfBar(index)),
      UsagePeriod.month => index % 7 == 0 ? '${index + 1}' : '',
    };
    // Wider than its bar on purpose: only every few bars carry one.
    return SizedBox(
      height: 14,
      child: OverflowBox(
        maxWidth: 40,
        child: Text(
          text,
          maxLines: 1,
          softWrap: false,
          style: AppTextStyle.caption2
              .of(context)
              .copyWith(color: context.colorScheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

class _Share extends StatelessWidget {
  const _Share({required this.label, required this.value, required this.dot});

  final String label;
  final int value;
  final Color dot;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: ShapeDecoration(
          color: DashboardColors.of(context).tone,
          shape: AppShape.all(AppCorner.md),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 2,
          children: [
            Row(
              spacing: 6,
              children: [
                SizedBox.square(
                  dimension: 8,
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: dot,
                      shape: AppShape.full,
                    ),
                  ),
                ),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: DashboardText.cardTitle(context),
                  ),
                ),
              ],
            ),
            Text(
              dashboardTraffic(value),
              style: DashboardText.figure(context, AppTextStyle.title3),
            ),
          ],
        ),
      ),
    );
  }
}

/// The M3 Expressive wavy circular indicator: a wave up to [share], a gap,
/// then the track.
class UsageRingPainter extends CustomPainter {
  const UsageRingPainter({
    required this.share,
    required this.active,
    required this.track,
  });

  static const _stroke = 7.0;
  static const _wave = 2.0;
  static const _waveLength = 11.0;

  final double share;
  final Color active;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2 - _stroke / 2 - _wave;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = _stroke
      ..strokeCap = StrokeCap.round;
    const full = 2 * math.pi;
    final gap = (_stroke + 4) / 2 / radius;
    final waves = math.max(6, (full * radius / _waveLength).round());

    void arc(double start, double end, Color color, {required bool wavy}) {
      final steps = math.max(2, ((end - start) / 0.04).ceil());
      final path = Path();
      for (var step = 0; step <= steps; step++) {
        final angle = start + (end - start) * step / steps;
        final reach = radius + (wavy ? _wave * math.sin(waves * angle) : 0);
        final point =
            center + Offset(math.sin(angle), -math.cos(angle)) * reach;
        step == 0
            ? path.moveTo(point.dx, point.dy)
            : path.lineTo(point.dx, point.dy);
      }
      canvas.drawPath(path, paint..color = color);
    }

    if (share <= 0.005) {
      arc(0, full, track, wavy: false);
    } else if (share >= 0.995) {
      arc(0, full, active, wavy: true);
    } else {
      final end = share * full;
      arc(gap, math.max(gap + 0.01, end - gap), active, wavy: true);
      arc(math.min(end + gap, full - gap), full - gap, track, wavy: false);
    }
  }

  @override
  bool shouldRepaint(UsageRingPainter oldDelegate) =>
      oldDelegate.share != share ||
      oldDelegate.active != active ||
      oldDelegate.track != track;
}
