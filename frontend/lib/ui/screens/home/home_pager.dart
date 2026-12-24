// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';

/// 手机首页四个标签之间的位置，页面和底栏的选中块都跟着它走。
class HomePager extends ChangeNotifier {
  HomePager({
    required TickerProvider vsync,
    required int initial,
    required this.count,
    required this.onSelected,
  })  : _reported = initial,
        _c = AnimationController.unbounded(
            value: initial.toDouble(), vsync: vsync) {
    _c.addListener(notifyListeners);
  }

  /// 松手超过这个速度（点/秒）就翻页，不管滑了多远。
  static const double _flingVelocity = 350;

  final AnimationController _c;
  final int count;

  /// 滑动后真正停下来的那一页。中途又被拖回原页的不算到过，不通知。
  final ValueChanged<int> onSelected;

  /// 上次告诉外面的页，[jumpTo] 时外面自己知道。
  int _reported;
  int _from = 0;

  /// 正滑向的页，和这次按下时的位置：翻页途中只点了一下、没有拖动的，接着滑完。
  int? _target;
  double _pressedAt = 0;
  bool _dragging = false;

  double get page => _c.value;

  /// 正在跟手，或松手后正滑到位。底栏的选中块这时直接跟着 [page]，不另做动画。
  bool get following => _dragging || _c.isAnimating;

  /// 点底栏、推送跳转：页面直接换（照 Telegram），选中块由底栏自己滑过去。
  void jumpTo(int index) {
    _dragging = false;
    _target = null;
    _reported = index;
    _c.value = index.toDouble(); // 会停掉正在跑的动画
    notifyListeners();
  }

  void dragStart() {
    _pressedAt = _c.value;
    _from = _c.value.round();
    _dragging = true;
    _c.stop();
  }

  void dragBy(double pages) {
    if (!_dragging) return;
    // 一次最多翻一页
    _c.value = (_c.value - pages)
        .clamp(_from - 1.0, _from + 1.0)
        .clamp(0.0, count - 1.0)
        .toDouble();
  }

  void dragEnd(double velocity) {
    if (!_dragging) return;
    _dragging = false;
    final page = _c.value;
    final interrupted = page == _pressedAt ? _target : null;
    final to = interrupted ?? (velocity.abs() < _flingVelocity
            ? page.round()
            : velocity < 0
                ? page.floor() + 1
                : page.ceil() - 1)
        .clamp(_from - 1, _from + 1)
        .clamp(0, count - 1)
        .toInt();
    _target = to;
    _c
        .animateTo(to.toDouble(),
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic)
        // 半路被打断（又拖了一下、点了底栏）时不会走到这里
        .then((_) {
      _target = null;
      if (to != _reported) {
        _reported = to;
        onSelected(to);
      }
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }
}

/// 首页的四个标签页。手机上能左右滑动切换；电脑上是普通的 [IndexedStack]。
///
/// 四页一直都在，和 [IndexedStack] 一样：不重建、不重新请求，滚动位置也留着。
class HomePages extends StatelessWidget {
  const HomePages({
    super.key,
    required this.index,
    required this.pager,
    this.swipeable = true,
    required this.children,
  });

  final int index;
  final HomePager pager;
  final bool swipeable;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    if (DesktopLayout.enabled) {
      return IndexedStack(index: index, children: children);
    }
    return LayoutBuilder(
      builder: (context, box) {
        final width = box.maxWidth;
        return NotificationListener<OverscrollNotification>(
          // 页面里自己能横滑的（好友请求页）滑到头了，接着翻首页的页
          onNotification: (n) {
            final drag = n.dragDetails;
            // 筛选条滑到头不翻页，只认整页的
            if (n.metrics is! PageMetrics || drag == null) return false;
            if (!pager._dragging) pager.dragStart();
            pager.dragBy(-n.overscroll / width);
            return false;
          },
          child: NotificationListener<ScrollEndNotification>(
            onNotification: (n) {
              if (n.metrics is PageMetrics) {
                pager.dragEnd(n.dragDetails?.primaryVelocity ?? 0);
              }
              return false;
            },
            child: GestureDetector(
              // 翻页途中页面不接点击，还要能接着拖
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onHorizontalDragStart:
                  swipeable ? (_) => pager.dragStart() : null,
              onHorizontalDragUpdate: !swipeable
                  ? null
                  : (d) => pager.dragBy((d.primaryDelta ?? 0) / width),
              onHorizontalDragEnd: (d) =>
                  pager.dragEnd(d.primaryVelocity ?? 0),
              onHorizontalDragCancel: () => pager.dragEnd(0),
              child: ClipRect(
                child: AnimatedBuilder(
                  animation: pager,
                  // 翻页途中点到的按钮属于正在离开的那一页，一律不算
                  builder: (context, _) => IgnorePointer(
                    ignoring: pager.following,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        for (var i = 0; i < children.length; i++)
                          _page(i, (i - pager.page), children[i]),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  static Widget _page(int i, double offset, Widget child) {
    final hidden = offset.abs() >= 1;
    return Offstage(
      key: ValueKey(i),
      offstage: hidden,
      child: ExcludeFocus(
        excluding: hidden,
        child: FractionalTranslation(
          translation: Offset(hidden ? 0 : offset, 0),
          child: RepaintBoundary(child: child),
        ),
      ),
    );
  }
}
