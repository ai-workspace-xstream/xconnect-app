import 'dart:ui' show ImageFilter;
import 'package:material_ui/material_ui.dart';
import '../utils/app_theme.dart';

/// Blur only the small floating controls. Content panels share the edge
/// treatment without a backdrop pass for every scrolling row.
class GlassSurface extends StatelessWidget {
  const GlassSurface(
      {super.key, required this.child, this.corner = AppRadius.pill});
  final double corner;
  final Widget child;

  static BoxDecoration panel(BuildContext context,
      {double radius = 22, bool floating = false}) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final high = MediaQuery.highContrastOf(context);
    final base = context.xColors.cardBackground;
    final edge = Theme.of(context).colorScheme.onSurface;
    return BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color.lerp(base, Colors.white, dark ? 0.06 : 0)!
                  .withValues(alpha: high ? 1 : .94),
              base.withValues(
                  alpha: high
                      ? 1
                      : floating
                          ? 0.61
                          : .79),
              base.withValues(alpha: high ? 1 : .89),
            ]),
        border: Border.all(
            width: high ? 1.5 : .7,
            color: edge.withValues(
                alpha: high
                    ? 0.55
                    : floating
                        ? 0.18
                        : .09)),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withValues(
                  alpha: dark
                      ? 0.15
                      : floating
                          ? 0.065
                          : .028),
              blurRadius: floating ? 22 : 16,
              offset: const Offset(0, 6))
        ]);
  }

  @override
  Widget build(BuildContext context) {
    final decoration = panel(context, radius: corner, floating: true);
    final radius = BorderRadius.circular(corner);
    return DecoratedBox(
        decoration: BoxDecoration(
            borderRadius: radius, boxShadow: decoration.boxShadow),
        child: ClipRRect(
            borderRadius: radius,
            child: BackdropFilter(
                enabled: !MediaQuery.highContrastOf(context),
                filter: ImageFilter.blur(sigmaX: 17, sigmaY: 17),
                child: DecoratedBox(
                    decoration: decoration.copyWith(boxShadow: const []),
                    child: DecoratedBox(
                        position: DecorationPosition.foreground,
                        decoration: BoxDecoration(
                            borderRadius: radius,
                            border: Border.all(
                                width: 1.2,
                                strokeAlign: BorderSide.strokeAlignInside,
                                color: Colors.white.withValues(
                                    alpha: Theme.of(context).brightness ==
                                            Brightness.dark
                                        ? 0.08
                                        : .62))),
                        child: Padding(
                            padding: const EdgeInsets.all(1),
                            child: Material(
                                type: MaterialType.transparency,
                                child: child)))))));
  }
}

class GlassDock extends StatelessWidget {
  const GlassDock(
      {super.key,
      required this.index,
      required this.onSelect,
      required this.items});
  final int index;
  final ValueChanged<int> onSelect;
  final List<({String label, Widget icon})> items;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final duration = AppMotion.of(context, AppMotion.standard);
    return SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(20, 8, 20, 12),
        child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 430),
                child: GlassSurface(
                    child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: SizedBox(
                            height: 52,
                            child: Stack(children: [
                              AnimatedAlign(
                                  duration: duration,
                                  curve: Curves.easeOutCubic,
                                  alignment: AlignmentDirectional(
                                      2 * index / (items.length - 1) - 1, 0),
                                  child: FractionallySizedBox(
                                      widthFactor: 1 / items.length,
                                      heightFactor: 1,
                                      child: DecoratedBox(
                                          decoration: BoxDecoration(
                                              borderRadius:
                                                  BorderRadius.circular(
                                                      AppRadius.pill),
                                              gradient: LinearGradient(
                                                  begin: Alignment.topCenter,
                                                  end: Alignment.bottomCenter,
                                                  colors: [
                                                    cs.primary
                                                        .withValues(alpha: .14),
                                                    cs.onSurface
                                                        .withValues(alpha: .065)
                                                  ]))))),
                              Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    for (final (i, item) in items.indexed)
                                      Expanded(
                                          child: Semantics(
                                              button: true,
                                              selected: index == i,
                                              label: item.label,
                                              child: Tooltip(
                                                  message: item.label,
                                                  excludeFromSemantics: true,
                                                  child: InkWell(
                                                      customBorder:
                                                          const StadiumBorder(),
                                                      onTap: () => onSelect(i),
                                                      child: Center(
                                                          child: AnimatedScale(
                                                              scale: index == i
                                                                  ? 1.08
                                                                  : 1,
                                                              duration:
                                                                  duration,
                                                              child: IconTheme(
                                                                  data: IconThemeData(
                                                                      size: 25,
                                                                      color: index ==
                                                                              i
                                                                          ? cs
                                                                              .primary
                                                                          : cs
                                                                              .onSurfaceVariant),
                                                                  child: item
                                                                      .icon)))))))
                                  ])
                            ])))))));
  }
}
