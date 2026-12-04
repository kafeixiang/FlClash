import 'package:flutter/widgets.dart';

/// Tells when a card takes the front place or shows something else there.
class LandOnArrival extends StatefulWidget {
  const LandOnArrival({
    super.key,
    required this.front,
    required this.content,
    required this.onArrival,
    required this.child,
  });

  final bool front;
  final Object content;
  final VoidCallback onArrival;
  final Widget child;

  @override
  State<LandOnArrival> createState() => _LandOnArrivalState();
}

class _LandOnArrivalState extends State<LandOnArrival> {
  @override
  void initState() {
    super.initState();
    if (widget.front) widget.onArrival();
  }

  @override
  void didUpdateWidget(LandOnArrival oldWidget) {
    super.didUpdateWidget(oldWidget);
    final arrived = !oldWidget.front || oldWidget.content != widget.content;
    if (widget.front && arrived) widget.onArrival();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

// A remote has no Tab, so focus has to rest on a control for one to be used.
void landOnFrontCard(FocusNode deck) {
  final controls = deck.traversalDescendants.toList();
  if (controls.contains(FocusManager.instance.primaryFocus)) return;
  var target = controls.firstOrNull ?? deck;
  for (final control in controls) {
    if (control.rect.center.dy > target.rect.bottom) target = control;
  }
  if (!target.hasPrimaryFocus) target.requestFocus();
}

bool moveWithinFrontCard(FocusNode deck, int direction) {
  final focused = FocusManager.instance.primaryFocus;
  if (focused == null || focused == deck) return false;
  final from = focused.rect;
  double gapTo(FocusNode node) => direction > 0
      ? node.rect.center.dy - from.bottom
      : from.top - node.rect.center.dy;
  final ahead = deck.traversalDescendants
      .where((node) => node != focused && gapTo(node) >= 0)
      .toList();
  if (ahead.isEmpty) return false;
  ahead.reduce((a, b) => gapTo(a) <= gapTo(b) ? a : b).requestFocus();
  return true;
}
