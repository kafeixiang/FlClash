import 'dart:math' as math;

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';

import 'style.dart';
import 'widget_registry.dart';
import 'package:prism_ui/prism_ui.dart';

// A medium iOS widget's: Home screen edit mode in .agents/ios-measurements.md.
const _swayLoop = Duration(milliseconds: 5120);
const _turnsPerLoop = 20;
const _shiftsPerLoop = (x: 19, y: 18);
const _swayPhaseStep = 1.7;
const _swayTurn = 0.0075;
const _swayShift = 0.1;
const _liftGrowth = 0.1;
const _liftReach = 16.0;

/// [shown] with the cards [platform] cannot show where they were among the
/// rest of [saved].
List<DashboardWidget> dashboardWidgetsKeeping(
  List<DashboardWidget> saved,
  List<DashboardWidget> shown,
  SupportPlatform platform,
) {
  final result = [...shown];
  var at = 0;
  for (final card in saved) {
    if (card.platforms.contains(platform)) {
      final index = result.indexOf(card);
      if (index != -1) at = index + 1;
    } else {
      result.insert(at++, card);
    }
  }
  return result;
}

class DashboardEditSway extends AnimatedWidget {
  const DashboardEditSway({
    super.key,
    required Animation<double> sway,
    required this.seed,
    this.strength = 1,
    required this.child,
  }) : super(listenable: sway);

  static const loop = _swayLoop;

  final int seed;
  final double strength;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final loop = (listenable as Animation<double>).value * 2 * math.pi;
    final phase = seed * _swayPhaseStep;
    double swing(int perLoop, int turn) =>
        math.sin(loop * perLoop + phase * turn);
    return Transform.translate(
      offset:
          Offset(swing(_shiftsPerLoop.x, 2), swing(_shiftsPerLoop.y, 3)) *
          (_swayShift * strength),
      child: Transform.rotate(
        angle: swing(_turnsPerLoop, 1) * _swayTurn * strength,
        child: child,
      ),
    );
  }
}

/// A block that is no single card passes no [shape] and casts no shadow.
class DashboardEditLift extends StatelessWidget {
  const DashboardEditLift({
    super.key,
    required this.lift,
    required this.shape,
    required this.child,
  });

  final double lift;
  final ShapeBorder? shape;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final shape = this.shape;
    return LayoutBuilder(
      builder: (context, constraints) => Transform.scale(
        scale:
            1 +
            math.min(_liftGrowth, 2 * _liftReach / constraints.maxWidth) * lift,
        child: DecoratedBox(
          decoration: shape == null || lift == 0
              ? const BoxDecoration()
              : ShapeDecoration(
                  shape: shape,
                  shadows: [
                    for (final shadow in DashboardShadows.e2(context))
                      shadow.copyWith(
                        color: shadow.color.withValues(
                          alpha: shadow.color.a * lift,
                        ),
                      ),
                  ],
                ),
          child: child,
        ),
      ),
    );
  }
}

class DashboardEditSectionLabel extends StatelessWidget {
  const DashboardEditSectionLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 10),
      child: Text(
        text,
        style: AppTextStyle.footnote
            .of(context, emphasized: true)
            .copyWith(color: context.colorScheme.onSurfaceVariant),
      ),
    );
  }
}

class DashboardEditRow extends StatelessWidget {
  const DashboardEditRow({super.key, required this.item, required this.onAdd});

  static const height = 64.0;
  static const gap = 8.0;

  final DashboardWidget item;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final colors = DashboardColors.of(context);
    final appLocalizations = context.appLocalizations;
    final label = item.label(context);
    final description = item.description(context);
    return Container(
      height: height,
      padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 8, 0),
      decoration: ShapeDecoration(
        color: colors.card.withValues(alpha: 0.55),
        shape: AppShape.all(DashboardCorner.mobileBlock),
      ),
      child: Row(
        spacing: 12,
        children: [
          DashboardEditBadge(
            glyph: AppGlyphs.add,
            tooltip: '${appLocalizations.add} $label',
            background: colorScheme.primary,
            foreground: colorScheme.onPrimary,
            onPressed: onAdd,
          ),
          Container(
            width: 40,
            height: 40,
            decoration: ShapeDecoration(
              color: colors.card,
              shape: AppShape.all(DashboardCorner.badge),
            ),
            child: Center(
              child: GlyphIcon(
                item.glyph,
                size: 20,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTextStyle.subheadline.of(context, emphasized: true),
                ),
                if (description != null)
                  Text(
                    description,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: DashboardText.label(context),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class DashboardEditBadge extends StatelessWidget {
  const DashboardEditBadge({
    super.key,
    required this.glyph,
    required this.tooltip,
    required this.background,
    required this.foreground,
    required this.onPressed,
  });

  static const size = 28.0;

  final Glyph glyph;
  final String tooltip;
  final Color background;
  final Color foreground;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: IconButton(
        tooltip: tooltip,
        padding: EdgeInsets.zero,
        style: ButtonStyle.from(
          backgroundColor: background,
          foregroundColor: foreground,
          minimumSize: const Size.square(size),
          fixedSize: const Size.square(size),
          tapTargetSize: TapTargetSize.shrinkWrap,
        ),
        onPressed: onPressed,
        icon: GlyphIcon(glyph, size: 16, color: foreground),
      ),
    );
  }
}
