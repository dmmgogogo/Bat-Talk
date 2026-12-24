// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import '../theme/tg_mac_metrics.dart';

/// 轻提示左边的小图标。
enum ToastKind {
  success(Icons.check_circle_rounded, Color(0xFF5BD778)),
  error(Icons.error_rounded, Color(0xFFFF7A72)),
  info(Icons.info_rounded, Colors.white);

  const ToastKind(this.icon, this.color);

  final IconData icon;
  final Color color;
}

/// 轻提示右侧的按钮，点了先收掉提示再执行 [onPressed]。
class ToastAction {
  const ToastAction(this.label, this.onPressed);

  final String label;
  final VoidCallback onPressed;
}

/// 轻提示的轻重。正在显示的比新来的重，新来的就不弹了。
enum ToastPriority {
  normal,

  /// 通话没接通的原因、服务器数据异常等。
  important,

  /// 为什么被退出登录。
  critical,
}

final _showing = Expando<ToastBar>();

/// 在 [messenger] 上弹一条轻提示，正在显示和还在排队的都让给它。
/// 有 [priority] 更高的正在显示时不弹，返回 null。
///
/// 页面关掉后还要提示的，事先取好 messenger 再调这个；平时用 showSnackBar。
/// [persist] 时不会自己消失，读屏开着时带按钮的也一样。
ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? showToastOn(
  ScaffoldMessengerState messenger,
  String message, {
  ToastKind? kind,
  ToastAction? action,
  Duration duration = const Duration(seconds: 4),
  bool persist = false,
  ToastPriority priority = ToastPriority.normal,
  VoidCallback? onVisible,
}) {
  final current = _showing[messenger];
  if (current != null && current.priority.index > priority.index) return null;
  messenger.clearSnackBars();
  final bar = ToastBar(
    message: message,
    kind: kind,
    toastAction: action,
    priority: priority,
    duration: duration,
    // 读屏时按钮要等用户找到它，不自动收掉
    persist: persist ||
        action != null &&
            MediaQuery.accessibleNavigationOf(messenger.context),
    onVisible: onVisible,
  );
  final controller = messenger.showSnackBar(bar);
  _showing[messenger] = bar;
  controller.closed.then((_) {
    if (_showing[messenger] == bar) _showing[messenger] = null;
  });
  return controller;
}

/// 深色半透明胶囊，通话界面里的提示和轻提示共用。
class ToastCapsule extends StatelessWidget {
  const ToastCapsule(
    this.message, {
    super.key,
    required this.color,
    this.kind,
    this.action,
    this.maxLines,
  });

  final String message;
  final Color color;
  final ToastKind? kind;
  final ToastAction? action;
  final int? maxLines;

  static const _actionColor = Color(0xFF6CB8FF);

  @override
  Widget build(BuildContext context) {
    final mac = DesktopLayout.enabled;
    final style = (Theme.of(context).textTheme.bodyMedium ?? const TextStyle())
        .copyWith(
            color: Colors.white,
            fontSize: mac ? TgMac.text : 14,
            height: 1.3,
            letterSpacing: 0,
            decoration: TextDecoration.none);
    final kind = this.kind, action = this.action;
    return Container(
      constraints: const BoxConstraints(maxWidth: 360),
      padding: EdgeInsets.only(
          left: kind == null ? 14 : 10, right: action == null ? 14 : 4),
      decoration:
          BoxDecoration(color: color, borderRadius: BorderRadius.circular(17)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (kind != null) ...[
            Icon(kind.icon, size: mac ? 17 : 19, color: kind.color),
            const SizedBox(width: 7),
          ],
          Flexible(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(message,
                  textAlign: kind == null && action == null
                      ? TextAlign.center
                      : TextAlign.start,
                  maxLines: maxLines,
                  overflow: maxLines == null ? null : TextOverflow.ellipsis,
                  style: style),
            ),
          ),
          if (action != null)
            // 长按钮最多占一半，不把说明挤没
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 170),
              child: TextButton(
                onPressed: action.onPressed,
                style: TextButton.styleFrom(
                  foregroundColor: _actionColor,
                  minimumSize: Size(0, mac ? 28 : 36),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  shape: const StadiumBorder(),
                ),
                child: Text(action.label,
                    style: style.copyWith(
                        color: _actionColor, fontWeight: FontWeight.w600)),
              ),
            ),
        ],
      ),
    );
  }
}

/// 轻提示。借 [ScaffoldMessenger] 排队、计时、避开键盘和底栏，样子自己画：
/// 宽度随文字，两侧空白处照样能点到下面。
class ToastBar extends SnackBar {
  ToastBar({
    super.key,
    required this.message,
    this.kind,
    this.toastAction,
    this.priority = ToastPriority.normal,
    Object? heroTag,
    super.duration,
    super.persist,
    super.onVisible,
    super.animation,
  })  : heroTag = heroTag ?? Object(),
        super(content: Text(message), behavior: SnackBarBehavior.floating);

  final String message;
  final ToastKind? kind;
  final ToastAction? toastAction;
  final ToastPriority priority;

  /// 每条一个：同一条在前后两页各有一份，切换页面时合成一份；两栏里文字相同的互不相干。
  final Object heroTag;

  /// ScaffoldMessenger 显示之前会换上自己的动画，仍要是 [ToastBar]。
  @override
  SnackBar withAnimation(Animation<double> newAnimation, {Key? fallbackKey}) =>
      ToastBar(
        key: key ?? fallbackKey,
        message: message,
        kind: kind,
        toastAction: toastAction,
        priority: priority,
        heroTag: heroTag,
        duration: duration,
        persist: persist,
        onVisible: onVisible,
        animation: newAnimation,
      );

  @override
  State<SnackBar> createState() => _ToastBarState();
}

class _ToastBarState extends State<SnackBar> {
  /// 离底栏、输入框或屏幕底边。
  static const double _gap = 12;

  final _dismissKey = UniqueKey();
  late final _fade =
      CurvedAnimation(parent: widget.animation!, curve: Curves.easeOut);
  bool _shown = false;
  bool _acted = false;
  double _covered = 0;

  ToastBar get _toast => widget as ToastBar;

  @override
  void initState() {
    super.initState();
    widget.animation!.addStatusListener(_onStatus);
    _watch();
  }

  @override
  void dispose() {
    widget.animation!.removeStatusListener(_onStatus);
    _fade.dispose();
    super.dispose();
  }

  void _onStatus(AnimationStatus status) {
    if (!status.isCompleted || _shown) return;
    _shown = true;
    widget.onVisible?.call();
  }

  /// 显示期间每画一帧量一次：输入框会变高，表情面板会展开。
  void _watch() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final covered = _measure();
        if ((covered - _covered).abs() > 0.5) {
          setState(() => _covered = covered);
        }
        _watch();
      });

  /// 同一个 Scaffold 里的 [ToastObstacle] 从本条的底边往上挡住多高。
  double _measure() {
    final scaffold = Scaffold.maybeOf(context);
    final box = context.findRenderObject();
    if (scaffold == null || box is! RenderBox || !box.hasSize) return 0;
    final bottom = box.localToGlobal(Offset(0, box.size.height)).dy;
    var covered = 0.0;
    for (final obstacle in _ToastObstacleState._all) {
      if (!obstacle._within(scaffold)) continue;
      final other = obstacle.context.findRenderObject();
      if (other is! RenderBox || !other.hasSize || !other.attached) continue;
      covered = math.max(covered, bottom - other.localToGlobal(Offset.zero).dy);
    }
    return covered;
  }

  @override
  Widget build(BuildContext context) {
    final toast = _toast;
    final messenger = ScaffoldMessenger.of(context);
    final action = toast.toastAction;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final safe = MediaQuery.paddingOf(context);
    final capsule = Semantics(
      container: true,
      liveRegion: true,
      onDismiss: () => messenger.removeCurrentSnackBar(
          reason: SnackBarClosedReason.dismiss),
      child: Dismissible(
        key: _dismissKey,
        direction: DismissDirection.down,
        resizeDuration: null,
        behavior: HitTestBehavior.deferToChild,
        onDismissed: (_) => messenger.removeCurrentSnackBar(
            reason: SnackBarClosedReason.swipe),
        child: ToastCapsule(
          toast.message,
          // 夜间底色本来就黑，用浅一档的灰才看得出来
          color: dark ? const Color(0xF03A3A3D) : const Color(0xD1000000),
          kind: toast.kind,
          maxLines: 6,
          action: action == null
              ? null
              : ToastAction(action.label, () {
                  // 收起动画期间再点不算
                  if (_acted) return;
                  _acted = true;
                  messenger.hideCurrentSnackBar(
                      reason: SnackBarClosedReason.action);
                  action.onPressed();
                }),
        ),
      ),
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(
          safe.left + 12,
          0,
          safe.right + 12,
          // 有底栏或输入框时，它自己已经让开了 Home 指示条
          _covered > 0 ? _covered + _gap : math.max(safe.bottom, _gap)),
      child: Align(
        heightFactor: 1,
        child: FadeTransition(
          opacity: _fade,
          // 前后两页都画着这一条，切换页面时只留一份，和系统提示条一样
          child: Hero(
            tag: toast.heroTag,
            transitionOnUserGestures: true,
            child: Material(type: MaterialType.transparency, child: capsule),
          ),
        ),
      ),
    );
  }
}

/// 包住页面里浮在底部、轻提示不能挡住的东西（输入框、多选时的按钮）。
/// Scaffold 的 bottomNavigationBar 不用包，提示本来就在它上面。
class ToastObstacle extends StatefulWidget {
  const ToastObstacle({super.key, required this.child});

  final Widget child;

  @override
  State<ToastObstacle> createState() => _ToastObstacleState();
}

class _ToastObstacleState extends State<ToastObstacle> {
  static final _all = <_ToastObstacleState>{};

  @override
  void initState() {
    super.initState();
    _all.add(this);
  }

  @override
  void dispose() {
    _all.remove(this);
    super.dispose();
  }

  bool _within(ScaffoldState target) {
    if (!mounted) return false;
    var scaffold = context.findAncestorStateOfType<ScaffoldState>();
    while (scaffold != null && scaffold != target) {
      scaffold = scaffold.context.findAncestorStateOfType<ScaffoldState>();
    }
    return scaffold != null;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
