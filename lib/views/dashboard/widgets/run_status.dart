import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:prism_ui/prism_ui.dart';

import 'card.dart';
import 'current_outbound_toggle.dart';
import 'outbound_mode.dart';
import 'profile_detail.dart';

// A cell's press surface reaches this far past its text, which stays in line
// with the header above it.
const _cellInset = EdgeInsets.symmetric(horizontal: 8, vertical: 4);
const _pickerSize = 14.0;

/// The title both status cards open with, beside the tunnel's state.
class StatusCardHeader extends StatelessWidget {
  const StatusCardHeader({
    super.key,
    required this.running,
    required this.suspended,
  });

  final bool running;
  final bool suspended;

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final (label, tone) = suspended
        ? (appLocalizations.suspended, DashboardChipTone.warn)
        : running
        ? (appLocalizations.running, DashboardChipTone.ok)
        : (appLocalizations.notRunning, DashboardChipTone.idle);
    return DashboardCardHeader(
      glyph: AppGlyphs.status,
      title: appLocalizations.status,
      leading: [DashboardChip(label: label, tone: tone, dot: running)],
    );
  }
}

typedef _Metrics = ({
  EdgeInsetsDirectional padding,
  double gap,
  double figureTop,
  double cellGap,
  AppTextStyle figure,
  double buttonSize,
  double buttonSlot,
});

_Metrics _metricsOf(DashboardDensity density) => switch (density) {
  DashboardDensity.standard => (
    padding: const EdgeInsetsDirectional.fromSTEB(22, 20, 22, 20),
    gap: 16,
    figureTop: 8,
    cellGap: 28,
    figure: AppTextStyle.largeTitle,
    buttonSize: 104,
    buttonSlot: 120,
  ),
  DashboardDensity.compact => (
    padding: const EdgeInsetsDirectional.fromSTEB(20, 16, 20, 16),
    gap: 16,
    figureTop: 6,
    cellGap: 22,
    figure: AppTextStyle.title1,
    buttonSize: 84,
    buttonSlot: 100,
  ),
  DashboardDensity.mobile => (
    padding: const EdgeInsetsDirectional.fromSTEB(20, 18, 18, 18),
    gap: 10,
    figureTop: 10,
    cellGap: 24,
    figure: AppTextStyle.largeTitle,
    buttonSize: 100,
    buttonSlot: 100,
  ),
};

/// The status card that asks the network nothing: how long the tunnel has
/// run, over the profile and the outbound mode it runs under, each switched
/// from here.
class RunStatusCard extends ConsumerWidget {
  const RunStatusCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final density = DashboardDensityScope.of(context);
    final running = ref.watch(isStartProvider);
    final suspended = running && ref.watch(suspendProvider);
    final metrics = _metricsOf(density);
    final padding = metrics.padding;
    final text = EdgeInsetsDirectional.only(start: _cellInset.left);
    return DashboardCard(
      padding: padding.subtract(
        EdgeInsetsDirectional.only(
          start: _cellInset.left,
          bottom: _cellInset.bottom,
        ),
      ),
      semanticLabel: context.appLocalizations.status,
      child: Row(
        spacing: metrics.gap,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: text,
                  child: StatusCardHeader(
                    running: running,
                    suspended: suspended,
                  ),
                ),
                SizedBox(height: metrics.figureTop),
                Padding(
                  padding: text,
                  child: RepaintBoundary(
                    child: _RunTime(style: metrics.figure),
                  ),
                ),
                if (density.isDesktop)
                  const Spacer()
                else
                  SizedBox(height: 16 - _cellInset.top),
                _Cells(gap: metrics.cellGap - _cellInset.horizontal),
              ],
            ),
          ),
          SizedBox(
            width: metrics.buttonSlot,
            child: Center(
              child: BloomStartToggle(
                size: metrics.buttonSize,
                running: running,
                suspended: suspended,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RunTime extends ConsumerWidget {
  const _RunTime({required this.style});

  final AppTextStyle style;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final runTime = ref.watch(runTimeProvider);
    return Semantics(
      label: context.appLocalizations.runTime,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: AlignmentDirectional.centerStart,
        child: Text(
          getTimeText(runTime),
          maxLines: 1,
          style: DashboardText.figure(
            context,
            style,
            color: runTime == null
                ? context.colorScheme.onSurfaceVariant
                : null,
          ),
        ),
      ),
    );
  }
}

class _Cells extends ConsumerWidget {
  const _Cells({required this.gap});

  final double gap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final profile = ref.watch(
      currentProfileProvider.select((profile) => profile?.realLabel),
    );
    final switchable = ref.watch(
      profilesProvider.select((profiles) => profiles.length > 1),
    );
    final mode = ref.watch(
      patchClashConfigProvider.select((state) => state.mode),
    );
    return Row(
      spacing: gap,
      children: [
        Flexible(
          child: _Cell(
            label: appLocalizations.profile,
            value: profile ?? appLocalizations.addProfile,
            semanticLabel: appLocalizations.switchProfile,
            picks: switchable,
            onPressed: () => showProfilesSheet(context),
          ),
        ),
        // With no profile there are no rules or proxies, so every mode goes
        // direct.
        if (profile == null)
          _Cell(label: appLocalizations.outboundMode, value: '—')
        else
          PopupAnchor(
            placement: PopupPlacement.overAnchorStart,
            targetBuilder: (open) => _Cell(
              label: appLocalizations.outboundMode,
              value: mode.label,
              picks: true,
              onPressed: open,
            ),
            popupBuilder: (_) => PopupMenu(
              items: [
                for (final item in Mode.values)
                  PopupMenuItem(
                    label: item.label,
                    glyph: outboundModeGlyphOf(item),
                    checked: item == mode,
                    onPressed: () => changeOutboundMode(ref, item),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _Cell extends StatelessWidget {
  const _Cell({
    required this.label,
    required this.value,
    this.semanticLabel,
    this.picks = false,
    this.onPressed,
  });

  final String label;
  final String value;
  final String? semanticLabel;

  /// Whether pressing it offers other values to pick from.
  final bool picks;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final secondary = context.colorScheme.onSurfaceVariant;
    return PressSurface(
      fill: Colors.transparent,
      shape: AppShape.all(AppCorner.sm),
      padding: _cellInset,
      onPressed: onPressed,
      child: Semantics(
        label: semanticLabel,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 2,
          children: [
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: DashboardText.label(context),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 2,
              children: [
                Flexible(
                  child: EmojiText(
                    value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyle.subheadline.of(
                      context,
                      emphasized: true,
                    ),
                  ),
                ),
                if (picks)
                  GlyphIcon(
                    AppGlyphs.picker,
                    size: _pickerSize,
                    color: secondary,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
