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
}) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  return showGeneralDialog<T>(
    context: context,
    routeSettings: OwnedRoute.of(context),
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: dark ? const Color(0x73000000) : const Color(0x33000000),
    transitionDuration: const Duration(milliseconds: 200),
    transitionBuilder: (context, animation, _, child) {
      final t = CurvedAnimation(parent: animation, curve: Curves.easeOutCubic);
      return FadeTransition(
        opacity: t,
        child: ScaleTransition(
            scale: Tween<double>(begin: 0.94, end: 1).animate(t), child: child),
      );
    },
    pageBuilder: (context, _, __) =>
        _TgConfirm<T>(title: title, message: message, actions: actions),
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
  final route = RawDialogRoute<void>(
    settings: OwnedRoute.of(context),
    barrierDismissible: false,
    barrierColor: const Color(0x59000000),
    pageBuilder: (context, _, __) => PopScope(
      canPop: false,
      child: ValueListenableBuilder(
        valueListenable: progress,
        builder: (context, text, _) => _TgConfirm<void>(
          title: title,
          message: text,
          actions: [TgConfirmAction(stopLabel, null)],
          onTap: onStop,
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

class _TgConfirm<T> extends StatelessWidget {
  const _TgConfirm(
      {required this.title,
      required this.message,
      required this.actions,
      this.onTap});

  /// 不为空时点按钮只调它，不关框。
  final VoidCallback? onTap;

  static bool get _mac => DesktopLayout.enabled;
  static double get _width => _mac ? 270 : 306;
  static double get _radius => _mac ? 20 : 34;
  static double get _padding => _mac ? 14 : 16;
  static double get _button => _mac ? TgMac.control : 49;
  static double get _gap => _mac ? 7 : 8.5;

  final String title;
  final String message;
  final List<TgConfirmAction<T>> actions;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final radius = BorderRadius.circular(_radius);
    final scaler =
        MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.6);
    final red = dark ? const Color(0xFFFF5A52) : const Color(0xFFEB4034);

    Widget button(TgConfirmAction<T> action) => Padding(
          padding: EdgeInsets.only(top: _gap),
          child: Semantics(
            button: true,
            child: Material(
              color: (dark ? Colors.white : Colors.black)
                  .withValues(alpha: dark ? 0.12 : 0.10),
              shape: const StadiumBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onTap ?? () {
                  // 正在关了，连点的第二下不算
                  if (ModalRoute.of(context)?.isCurrent ?? false) {
                    Navigator.pop(context, action.value);
                  }
                },
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: _button),
                  child: Center(
                    heightFactor: 1,
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                          horizontal: 14, vertical: _mac ? 4 : 6),
                      child: Text(
                        action.label,
                        textAlign: TextAlign.center,
                        textScaler: scaler,
                        style: TextStyle(
                            fontSize: _mac ? TgMac.text : 17,
                            height: 1.2,
                            letterSpacing: 0,
                            color: action.destructive ? red : cs.onSurface),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

    return SafeArea(
      minimum: const EdgeInsets.all(12),
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(
              maxWidth: math.min(
                  _width, MediaQuery.sizeOf(context).width - 24)),
          child: DecoratedBox(
            decoration: BoxDecoration(borderRadius: radius, boxShadow: const [
              BoxShadow(
                  color: Color(0x26000000),
                  blurRadius: 36,
                  offset: Offset(0, 10)),
            ]),
            child: ClipRRect(
              borderRadius: radius,
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                child: Container(
                  foregroundDecoration: BoxDecoration(
                    borderRadius: radius,
                    border: Border.all(
                        color: Colors.white
                            .withValues(alpha: dark ? 0.14 : 0.7),
                        width: Tg.hairline),
                  ),
                  child: Material(
                    color: dark
                        ? const Color(0xD12A2A2D)
                        : const Color(0xD9F7F8FC),
                    child: SingleChildScrollView(
                      primary: false,
                      padding: EdgeInsets.fromLTRB(
                          _padding, _mac ? 18 : 22, _padding, _padding),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                            padding:
                                const EdgeInsets.symmetric(horizontal: 9),
                            child: Semantics(
                              header: true,
                              child: Text(title,
                                  textScaler: scaler,
                                  style: TextStyle(
                                      fontSize:
                                          _mac ? TgMac.dialogTitle : 17,
                                      height: 1.25,
                                      letterSpacing: 0,
                                      fontWeight: FontWeight.w600,
                                      color: cs.onSurface)),
                            ),
                          ),
                          const SizedBox(height: 7),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(9, 0, 9, 14),
                            child: Text(message,
                                textScaler: scaler,
                                style: TextStyle(
                                    fontSize: _mac ? TgMac.text : 15,
                                    height: 1.35,
                                    letterSpacing: 0,
                                    color: cs.onSurface)),
                          ),
                          for (final action in actions) button(action),
                        ],
                      ),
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
