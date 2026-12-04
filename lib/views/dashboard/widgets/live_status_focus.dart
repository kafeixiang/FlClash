import 'package:flutter/widgets.dart';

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
