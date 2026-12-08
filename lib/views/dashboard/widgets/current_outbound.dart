import 'dart:math' as math;

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/service_probe.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/ip_quality/labels.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/ip_quality.dart';
import 'package:fl_clash/providers/outbound_ip.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/providers/routed_probe.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:prism_ui/shapes/shapes.dart';

import 'card.dart';
import 'current_outbound_exit.dart';
import 'current_outbound_toggle.dart';
import 'run_status.dart';
import 'su_access_glow.dart';

const _builtinOutbounds = {'DIRECT', 'REJECT', 'REJECT-DROP', 'PASS'};

bool isBuiltinOutbound(String name) => _builtinOutbounds.contains(name);

const _decorationGrowth = 0.12;

const _decorationTurn = 2 * math.pi / 12;

/// The address the proxied traffic leaves by, next to the start button.
class CurrentOutboundCard extends ConsumerStatefulWidget {
  const CurrentOutboundCard({super.key});

  @override
  ConsumerState<CurrentOutboundCard> createState() =>
      _CurrentOutboundCardState();
}

class _CurrentOutboundCardState extends ConsumerState<CurrentOutboundCard> {
  late final OutboundIpProbe _probe;

  @override
  void initState() {
    super.initState();
    _probe = ref.read(outboundIpProbeProvider.notifier)..watch(routedOutbound);
  }

  @override
  void dispose() {
    _probe.unwatch(routedOutbound);
    super.dispose();
  }

  void _refresh(String? ip) {
    _probe.refresh(const [routedOutbound]);
    if (ip != null && ref.read(ipQualityProvider(ip)).hasError) {
      ref.invalidate(ipQualityProvider(ip));
    }
  }

  Widget _buildBackgroundDecoration(
    BuildContext context, {
    required DashboardDensity density,
    required _OutboundMetrics metrics,
    required bool isStart,
  }) {
    final colorScheme = context.colorScheme;
    final colors = DashboardColors.of(context);
    return Positioned.fill(
      child: ClipPath(
        clipper: ShapeBorderClipper(
          shape: AppShape.all(dashboardCardRadius(density)),
          textDirection: Directionality.of(context),
        ),
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            PositionedDirectional(
              end: metrics.decorationEnd,
              top: metrics.decorationTop,
              child: TweenAnimationBuilder<double>(
                tween: Tween(end: isStart ? 1 : 0),
                duration: context.motionDuration(outboundMorphDuration),
                curve: Curves.easeOutBack,
                builder: (_, progress, _) => Transform.rotate(
                  angle: _decorationTurn * progress,
                  child: Transform.scale(
                    scale: 1 + _decorationGrowth * progress,
                    child: ShapeBadge(
                      shape: MaterialShapes.cookie12Sided,
                      color: Color.lerp(
                        colors.tone,
                        Color.alphaBlend(
                          colorScheme.primary.withValues(alpha: 0.1),
                          colors.card,
                        ),
                        progress.clamp(0, 1),
                      )!,
                      size: metrics.decorationSize,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _wrapCard(
    BuildContext context, {
    required DashboardDensity density,
    required Widget content,
  }) {
    if (!suAccessGlowShown) {
      return DashboardCard(
        padding: EdgeInsets.zero,
        semanticLabel: context.appLocalizations.status,
        child: content,
      );
    }
    return SuAccessGlow(
      granted: ref.watch(rootAccessProvider).value ?? false,
      shape: AppShape.all(dashboardCardRadius(density)),
      child: content,
    );
  }

  @override
  Widget build(BuildContext context) {
    final density = DashboardDensityScope.of(context);
    final isStart = ref.watch(isStartProvider);
    final suspended = isStart && ref.watch(suspendProvider);
    final entry = ref.watch(
      outboundIpProbeProvider.select((state) => state.entryOf(routedOutbound)),
    );
    final ipInfo = entry.value;
    final phase = entry.phase;
    final failed = phase == ProbePhase.failed && ipInfo == null;
    final qualityState = ipInfo == null
        ? null
        : ref.watch(ipQualityProvider(ipInfo.ip));
    final quality = qualityState?.value;
    final qualityLoading =
        qualityState != null && quality == null && qualityState.isLoading;
    final loading = ipInfo == null ? !failed : qualityLoading;
    final metrics = _OutboundMetrics.of(density);
    final content = Stack(
      children: [
        _buildBackgroundDecoration(
          context,
          density: density,
          metrics: metrics,
          isStart: isStart,
        ),
        Padding(
          padding: metrics.padding,
          child: Row(
            spacing: metrics.gap,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    StatusCardHeader(running: isStart, suspended: suspended),
                    SizedBox(height: metrics.ipTop),
                    OutboundExitRow(
                      info: ipInfo,
                      failed: failed,
                      loading: loading,
                      checking: phase == ProbePhase.probing || qualityLoading,
                      onRefresh: () => _refresh(ipInfo?.ip),
                      quality: quality,
                      active: isStart,
                      badgeSize: metrics.badgeSize,
                      ipStyle: metrics.ip,
                      large: !density.isDesktop,
                    ),
                    if (density.isDesktop)
                      const Spacer()
                    else
                      const SizedBox(height: 16),
                    _Cells(
                      quality: quality,
                      loading: loading,
                      active: isStart && !suspended,
                      gap: metrics.cellGap,
                    ),
                  ],
                ),
              ),
              SizedBox(
                width: metrics.buttonSlot,
                child: Center(
                  child: OutboundStartToggle(
                    size: metrics.buttonSize,
                    running: isStart,
                    suspended: suspended,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
    return _wrapCard(context, density: density, content: content);
  }
}

class _OutboundMetrics {
  const _OutboundMetrics({
    required this.padding,
    required this.gap,
    required this.ipTop,
    required this.cellGap,
    required this.badgeSize,
    required this.ip,
    required this.buttonSize,
    required this.buttonSlot,
    required this.decorationSize,
    required this.decorationEnd,
    required this.decorationTop,
  });

  factory _OutboundMetrics.of(DashboardDensity density) => switch (density) {
    DashboardDensity.standard => _OutboundMetrics(
      padding: dashboardCardPadding(density),
      gap: 16,
      ipTop: 10,
      cellGap: 28,
      badgeSize: 48,
      ip: AppTextStyle.title1,
      buttonSize: 104,
      buttonSlot: 120,
      decorationSize: 290,
      decorationEnd: -64,
      decorationTop: -87,
    ),
    DashboardDensity.compact => _OutboundMetrics(
      padding: dashboardCardPadding(density),
      gap: 16,
      ipTop: 8,
      cellGap: 22,
      badgeSize: 40,
      ip: AppTextStyle.title2,
      buttonSize: 84,
      buttonSlot: 100,
      decorationSize: 250,
      decorationEnd: -64,
      decorationTop: -75,
    ),
    DashboardDensity.mobile => const _OutboundMetrics(
      padding: EdgeInsetsDirectional.fromSTEB(20, 18, 16, 18),
      gap: 10,
      ipTop: 12,
      cellGap: 24,
      badgeSize: 48,
      ip: AppTextStyle.title2,
      buttonSize: 88,
      buttonSlot: 88,
      decorationSize: 240,
      decorationEnd: -60,
      decorationTop: -66,
    ),
  };

  final EdgeInsetsGeometry padding;
  final double gap;
  final double ipTop;
  final double cellGap;
  final double badgeSize;
  final AppTextStyle ip;
  final double buttonSize;
  final double buttonSlot;
  final double decorationSize;
  final double decorationEnd;
  final double decorationTop;
}

class _Cells extends StatelessWidget {
  const _Cells({
    required this.quality,
    required this.loading,
    required this.active,
    required this.gap,
  });

  final IpQuality? quality;
  final bool loading;
  final bool active;
  final double gap;

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    return Row(
      spacing: gap,
      children: [
        _Cell(
          label: appLocalizations.runTime,
          value: active ? const _RunTimeValue() : const _Placeholder(),
        ),
        Flexible(
          child: _Cell(
            label: appLocalizations.ipScore,
            value: switch ((quality?.score, quality?.level)) {
              (final score?, final level?) => _ScoreValue(
                score: score,
                level: level,
              ),
              _ when loading => SkeletonText(
                width: 72,
                style: _cellStyle(context),
              ),
              _ => const _Placeholder(),
            },
          ),
        ),
      ],
    );
  }
}

class _ScoreValue extends StatelessWidget {
  const _ScoreValue({required this.score, required this.level});

  final int score;
  final IpQualityLevel level;

  @override
  Widget build(BuildContext context) {
    final fill = level.fill(context);
    final lit = IpQualityLevel.values.length - level.index;
    return Semantics(
      label: '$score ${level.label(context)}',
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 8,
        children: [
          Text('$score', maxLines: 1, style: _cellStyle(context)),
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 3,
            children: [
              for (var bar = 0; bar < IpQualityLevel.values.length; bar++)
                SizedBox(
                  width: 14,
                  height: 6,
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: bar < lit ? fill : fill.withValues(alpha: 0.22),
                      shape: AppShape.full,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Cell extends StatelessWidget {
  const _Cell({required this.label, required this.value});

  final String label;
  final Widget value;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: DashboardText.label(context),
        ),
        const SizedBox(height: 2),
        value,
      ],
    );
  }
}

TextStyle _cellStyle(BuildContext context) =>
    AppTextStyle.subheadline.of(context, emphasized: true).toTabular;

class _CellText extends StatelessWidget {
  const _CellText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: _cellStyle(context),
    );
  }
}

class _Placeholder extends StatelessWidget {
  const _Placeholder();

  @override
  Widget build(BuildContext context) {
    return Text('—', maxLines: 1, style: _cellStyle(context));
  }
}

class _RunTimeValue extends ConsumerWidget {
  const _RunTimeValue();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return _CellText(getTimeText(ref.watch(runTimeProvider)));
  }
}
