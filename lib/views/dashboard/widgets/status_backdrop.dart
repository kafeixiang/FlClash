import 'dart:math' as math;
import 'dart:ui' show clampDouble, lerpDouble;

import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:prism_ui/shapes/shapes.dart'
    show MaterialShapes, RoundedPolygonToPathExtension;

import 'card.dart';
import 'current_outbound_toggle.dart';

const _decorationGrowth = 0.12;
const _decorationTurn = 2 * math.pi / 12;

/// The classic style's twelve lobed shape behind the start button, which turns
/// and takes the primary tint as the tunnel starts.
class CookieBackdrop extends StatelessWidget {
  const CookieBackdrop({
    super.key,
    required this.running,
    required this.size,
    required this.end,
    required this.top,
  });

  final bool running;
  final double size;
  final double end;
  final double top;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final colors = DashboardColors.of(context);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        PositionedDirectional(
          end: end,
          top: top,
          child: TweenAnimationBuilder<double>(
            tween: Tween(end: running ? 1 : 0),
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
                  size: size,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

const _glowSpan = Duration(milliseconds: 700);
const _glowTint = Duration(milliseconds: 450);
const _glowClose = Duration(milliseconds: 420);
const _glowCurve = Cubic(0.2, 0.9, 0.3, 1);

const _degree = math.pi / 180;

/// One shape of the glow. [extent] and [shift], toward the card's content, are
/// in card heights, so the outer shape runs just past the card's edges.
typedef _GlowLayer = ({
  Path outline,
  double extent,
  double shift,
  double turn,
  double alpha,
});

final _glowLayers = <_GlowLayer>[
  (
    outline: MaterialShapes.cookie6Sided.toPath(),
    extent: 1.17,
    shift: -0.064,
    turn: -28 * _degree,
    alpha: 0.11,
  ),
  (
    outline: MaterialShapes.cookie9Sided.toPath(),
    extent: 0.87,
    shift: -0.016,
    turn: 20 * _degree,
    alpha: 0.17,
  ),
];

/// The bloom style's light around the start button: two cookie shapes, the outer
/// one fainter. They rest small and pale, open and deepen once as the tunnel
/// starts, and then hold still.
class GlowBackdrop extends StatefulWidget {
  const GlowBackdrop({
    super.key,
    required this.running,
    required this.centerFromEnd,
  });

  final bool running;

  /// How far the button's center stands from the card's end edge.
  final double centerFromEnd;

  @override
  State<GlowBackdrop> createState() => _GlowBackdropState();
}

class _GlowBackdropState extends State<GlowBackdrop>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    value: widget.running ? 1 : 0,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _controller
      ..duration = context.motionDuration(_glowSpan)
      ..reverseDuration = context.motionDuration(_glowClose);
  }

  @override
  void didUpdateWidget(GlowBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.running != widget.running) {
      widget.running ? _controller.forward() : _controller.reverse();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    return RepaintBoundary(
      child: CustomPaint(
        painter: _GlowPainter(
          time: _controller,
          color: colorScheme.primary,
          strength: colorScheme.brightness == Brightness.dark ? 1.4 : 1,
          centerFromEnd: widget.centerFromEnd,
          textDirection: Directionality.of(context),
        ),
      ),
    );
  }
}

class _GlowPainter extends CustomPainter {
  _GlowPainter({
    required this.time,
    required this.color,
    required this.strength,
    required this.centerFromEnd,
    required this.textDirection,
  }) : super(repaint: time);

  static const _restSize = 0.8;
  static const _restTurn = -22 * _degree;
  static const _restStrength = 0.68;

  final Animation<double> time;
  final Color color;
  final double strength;
  final double centerFromEnd;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    final tint = clampDouble(
      time.value * _glowSpan.inMicroseconds / _glowTint.inMicroseconds,
      0,
      1,
    );
    final open = _glowCurve.transform(time.value);
    final rtl = textDirection == TextDirection.rtl;
    canvas
      ..save()
      ..translate(
        rtl ? centerFromEnd : size.width - centerFromEnd,
        size.height / 2,
      )
      ..scale(rtl ? -1 : 1, 1)
      ..rotate(lerpDouble(_restTurn, 0, open)!)
      ..scale(size.height * lerpDouble(_restSize, 1, open)!);
    final depth = strength * lerpDouble(_restStrength, 1, tint)!;
    for (final layer in _glowLayers) {
      canvas
        ..save()
        ..translate(layer.shift, 0)
        ..rotate(layer.turn)
        ..scale(layer.extent)
        ..translate(-0.5, -0.5)
        ..drawPath(
          layer.outline,
          Paint()..color = color.withValues(alpha: layer.alpha * depth),
        )
        ..restore();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GlowPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.strength != strength ||
      oldDelegate.centerFromEnd != centerFromEnd ||
      oldDelegate.textDirection != textDirection;
}
