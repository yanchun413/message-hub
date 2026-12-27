import 'package:material_ui/material_ui.dart';

// Animate one opaque destination. There is never an outgoing chat on the stage.
class SurfaceEntrance extends StatelessWidget {
  const SurfaceEntrance({
    super.key,
    required this.child,
    this.returning = false,
  });
  final Widget child;
  final bool returning;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      duration: Duration(milliseconds: returning ? 135 : 175),
      curve: Curves.easeOutCubic,
      tween: Tween(begin: 0.0, end: 1.0),
      child: RepaintBoundary(child: child),
      builder: (_, t, content) => Transform.translate(
        offset: Offset((returning ? -6 : 10) * (1 - t), 0),
        child: Transform.scale(scale: 0.988 + 0.012 * t, child: content),
      ),
    );
  }
}

Route<T> detailRoute<T>(BuildContext context, WidgetBuilder builder) {
  final reduced = MediaQuery.disableAnimationsOf(context);
  return PageRouteBuilder<T>(
    transitionDuration: reduced
        ? Duration.zero
        : const Duration(milliseconds: 175),
    reverseTransitionDuration: Duration.zero,
    pageBuilder: (context, _, _) => ColoredBox(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SurfaceEntrance(child: builder(context)),
    ),
  );
}

// Taps jump straight to the destination. Only a horizontal drag moves the
// connected strip, leaving navigation, banners and the status bar stationary.
class TabPager extends StatefulWidget {
  const TabPager({
    super.key,
    required this.index,
    required this.count,
    required this.onChanged,
    required this.panel,
  });
  final int index, count;
  final ValueChanged<int> onChanged;
  final Widget Function(int) panel;
  @override
  State<TabPager> createState() => _TabPagerState();
}

class _TabPagerState extends State<TabPager> {
  late final pages = PageController(initialPage: widget.index, keepPage: false);
  @override
  void didUpdateWidget(TabPager oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index &&
        pages.hasClients &&
        pages.page?.round() != widget.index) {
      pages.jumpToPage(widget.index);
    }
  }

  @override
  void dispose() {
    pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PageView.builder(
    controller: pages,
    physics: const ClampingScrollPhysics(),
    itemCount: widget.count,
    onPageChanged: (index) {
      if (index != widget.index) widget.onChanged(index);
    },
    itemBuilder: (_, index) => widget.panel(index),
  );
}
