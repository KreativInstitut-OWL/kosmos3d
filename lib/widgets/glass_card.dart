import 'package:flutter/material.dart';

/// Opaque content surfaces preserve legibility; glass is reserved for navigation.
class GlassCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry margin;
  const GlassCard({
    super.key,
    required this.child,
    this.padding = EdgeInsets.zero,
    this.margin = const EdgeInsets.only(bottom: 12),
  });
  @override
  Widget build(BuildContext context) => Padding(
    padding: margin,
    // A Material (not a coloured box) so list tiles and buttons inside show
    // their tap ripple and selection colour on top of the card.
    child: Material(
      color: Theme.of(context).colorScheme.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(
          color: Theme.of(
            context,
          ).colorScheme.onSurface.withValues(alpha: 0.07),
        ),
      ),
      child: Padding(padding: padding, child: child),
    ),
  );
}
