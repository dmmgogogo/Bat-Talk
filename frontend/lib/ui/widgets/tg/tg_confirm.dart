import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';
import '../../route_stack.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../theme/tg_metrics.dart';

/// 确认框里的一个按钮，点了返回 [value]。
class TgConfirmAction<T> {
  const TgConfirmAction(this.label, this.value, {this.destructive = false});

  final String label;
  final T? value;
  final bool destructive;
}

/// 圆角半透明的确认框（照 Telegram iOS 版实拍图量的尺寸），按钮从上到下排。
/// 点框外等于取消，返回 null。
Future<T?> showTgConfirm<T>(
  BuildContext context, {
  required String title,
  required String message,
  required List<TgConfirmAction<T>> actions,
}) =>
    showTgDialog<T>(
      context,
      builder: (context) => TgDialog(
        title: title,
        content: Text(message),
        actions: [
          for (final action in actions)
            TgDialogButton(
              action.label,
              destructive: action.destructive,
              onPressed: () => Navigator.pop(context, action.value),
            ),
        ],
      ),
    );

/// 弹出一个 [TgDialog]。不传 [settings] 时跟着打开它的页面一起关。
Future<T?> showTgDialog<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  RouteSettings? settings,
}) =>
    Navigator.of(context, rootNavigator: true)
        .push(tgDialogRoute<T>(context, builder: builder, settings: settings));

/// [showTgDialog] 用的路由，要自己拿着它来关的才直接用。
DialogRoute<T> tgDialogRoute<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  RouteSettings? settings,
  bool barrierDismissible = true,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  final dark = Theme.of(context).brightness == Brightness.dark;
  return _TgDialogRoute<T>(
    context: context,
    settings: settings ?? OwnedRoute.of(context),
    barrierDismissible: barrierDismissible,
    barrierColor: dark ? const Color(0x73000000) : const Color(0x33000000),
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
    builder: builder,
  );
}

class _TgDialogRoute<T> extends DialogRoute<T> {
  _TgDialogRoute({
    required super.context,
    required super.builder,
    super.settings,
    super.barrierDismissible,
    super.barrierColor,
    super.themes,
    super.traversalEdgeBehavior,
  });

  @override
  Widget buildTransitions(BuildContext context, Animation<double> animation,
          Animation<double> secondaryAnimation, Widget child) =>
      super.buildTransitions(
        context,
        animation,
        secondaryAnimation,
        ScaleTransition(
          scale: animation.drive(Tween<double>(begin: 0.94, end: 1)
              .chain(CurveTween(curve: Curves.easeOutCubic))),
          child: child,
        ),
      );
}

/// 进行中的提示：[progress] 是会变的文字（如「3/20」），[stopLabel] 按钮点了调 [onStop]。
/// 点框外、按返回键都关不掉，只能由返回的函数关，页面已经不在时也能调。
VoidCallback showTgProgress(
  BuildContext context, {
  required String title,
  required ValueNotifier<String> progress,
  required String stopLabel,
  required VoidCallback onStop,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = tgDialogRoute<void>(
    context,
    barrierDismissible: false,
    builder: (context) => PopScope(
      canPop: false,
      child: ValueListenableBuilder(
        valueListenable: progress,
        builder: (context, text, _) => TgDialog(
          title: title,
          content: Text(text),
          actions: [TgDialogButton(stopLabel, onPressed: onStop)],
        ),
      ),
    ),
  );
  navigator.push(route);
  return () {
    if (!route.isActive) return;
    route.isCurrent ? navigator.pop() : navigator.removeRoute(route);
  };
}

/// 对话框的底板：圆角、半透明、模糊。加载框也用它。
class TgDialogPanel extends StatelessWidget {
  const TgDialogPanel({super.key, required this.radius, required this.child});

  final double radius;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final border = BorderRadius.circular(radius);
    return DecoratedBox(
      decoration: BoxDecoration(borderRadius: border, boxShadow: const [
        BoxShadow(
            color: Color(0x26000000), blurRadius: 36, offset: Offset(0, 10)),
      ]),
      child: ClipRRect(
        borderRadius: border,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
          child: Container(
            foregroundDecoration: BoxDecoration(
              borderRadius: border,
              border: Border.all(
                  color: Colors.white.withValues(alpha: dark ? 0.14 : 0.7),
                  width: Tg.hairline),
            ),
            child: Material(
              color: dark ? const Color(0xD12A2A2D) : const Color(0xD9F7F8FC),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

/// 所有对话框共用的样子：标题、内容、从上到下排的按钮（要做的事在上，取消在最下面）。
/// 放进 [showTgDialog] 里用。
class TgDialog extends StatelessWidget {
  const TgDialog({
    super.key,
    required this.title,
    this.icon,
    this.content,
    this.actions = const [],
    this.width,
  });

  final String title;

  /// 标题上面居中的图标。
  final IconData? icon;
  final Widget? content;
  final List<Widget> actions;

  /// 要放表单、文件列表时加宽；不传是确认框的宽度。
  final double? width;

  static bool get _mac => DesktopLayout.enabled;
  static double get _padding => _mac ? 14 : 16;

  /// 文字比按钮再往里缩一点。
  static const double _inset = 9;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final media = MediaQuery.of(context);
    final scale = media.textScaler.clamp(maxScaleFactor: 1.6);
    final side = EdgeInsets.symmetric(horizontal: _padding + _inset);
    // 内容太长时只滚内容，按钮留在外面；键盘弹出、按钮又多，放不下时整个框再滚
    final chrome = 90 +
        (icon == null ? 0 : 50) +
        actions.length *
            (TgDialogButton._gap + scale.scale(TgDialogButton._height));
    final room =
        media.size.height - media.viewInsets.bottom - media.padding.vertical;
    return AnimatedPadding(
      padding: media.viewInsets,
      duration: const Duration(milliseconds: 100),
      child: SafeArea(
        minimum: const EdgeInsets.all(12),
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(
                maxWidth: math.min(
                    width ?? (_mac ? 270 : 306), media.size.width - 24)),
            child: Semantics(
              scopesRoute: true,
              explicitChildNodes: true,
              namesRoute: true,
              label: title,
              child: MediaQuery(
                data: media.copyWith(textScaler: scale),
                child: TgDialogPanel(
                  radius: _mac ? 20 : 34,
                  child: SingleChildScrollView(
                    primary: false,
                    padding: EdgeInsets.only(top: _mac ? 18 : 22),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (icon != null)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Icon(icon,
                                size: _mac ? 32 : 40, color: cs.primary),
                          ),
                        Padding(
                          padding: side,
                          child: Semantics(
                            header: true,
                            child: Text(title,
                                textAlign:
                                    icon == null ? null : TextAlign.center,
                                style: TextStyle(
                                    fontSize: _mac ? TgMac.dialogTitle : 17,
                                    height: 1.25,
                                    letterSpacing: 0,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurface)),
                          ),
                        ),
                        if (content != null) ...[
                          const SizedBox(height: 7),
                          ConstrainedBox(
                            constraints: BoxConstraints(
                                maxHeight: math.max(120, room - 24 - chrome)),
                            child: SingleChildScrollView(
                              primary: false,
                              padding: side,
                              child: DefaultTextStyle.merge(
                                style: TextStyle(
                                    fontSize: _mac ? TgMac.text : 15,
                                    height: 1.35,
                                    letterSpacing: 0,
                                    color: cs.onSurface),
                                child: content!,
                              ),
                            ),
                          ),
                        ],
                        Padding(
                          padding: EdgeInsets.fromLTRB(
                              _padding, 14, _padding, _padding),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: actions,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// [TgDialog] 里的按钮。[onPressed] 为空时变灰、不能点。
class TgDialogButton extends StatelessWidget {
  const TgDialogButton(
    this.label, {
    super.key,
    required this.onPressed,
    this.destructive = false,
    this.autofocus = false,
  });

  final String label;
  final VoidCallback? onPressed;

  /// 不能撤销的操作，用红字。
  final bool destructive;

  /// 打开时焦点在这里，回车等于点它。
  final bool autofocus;

  static double get _height => DesktopLayout.enabled ? TgMac.control : 49;
  static double get _gap => DesktopLayout.enabled ? 7 : 8.5;

  @override
  Widget build(BuildContext context) {
    final mac = DesktopLayout.enabled;
    final cs = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final red = dark ? const Color(0xFFFF5A52) : const Color(0xFFEB4034);
    final color = destructive ? red : cs.onSurface;
    final onPressed = this.onPressed;
    return Padding(
      padding: EdgeInsets.only(top: _gap),
      child: Semantics(
        button: true,
        enabled: onPressed != null,
        child: Material(
          color: (dark ? Colors.white : Colors.black)
              .withValues(alpha: dark ? 0.12 : 0.10),
          shape: const StadiumBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            autofocus: autofocus,
            onTap: onPressed == null
                ? null
                : () {
                    // 正在关了，连点的第二下不算
                    if (ModalRoute.of(context)?.isCurrent ?? true) onPressed();
                  },
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: _height),
              child: Center(
                heightFactor: 1,
                child: Padding(
                  padding: EdgeInsets.symmetric(
                      horizontal: 14, vertical: mac ? 4 : 6),
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: mac ? TgMac.text : 17,
                        height: 1.2,
                        letterSpacing: 0,
                        color: onPressed == null
                            ? color.withValues(alpha: 0.35)
                            : color),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
