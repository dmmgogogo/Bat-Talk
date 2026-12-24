// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../platform/desktop_caps.dart';
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import '../ui/theme/tg_mac_metrics.dart';
import '../ui/widgets/tg/tg_confirm.dart';
import '../ui/widgets/toast.dart';
import 'exceptions.dart';

export '../ui/widgets/toast.dart' 
    show ToastAction, ToastKind, ToastPriority, showToastOn;

String _t(String key) => AppText(AppLanguageNotifier.currentLanguage()).t(key);

/// 弹一条轻提示，几秒后自己消失，见 [showToastOn]。
void showSnackBar(
  BuildContext context,
  String message, {
  ToastKind? kind,
  Duration duration = const Duration(seconds: 2),
  ToastPriority priority = ToastPriority.normal,
}) {
  if (!context.mounted) return;
  showToastOn(ScaffoldMessenger.of(context), message,
      kind: kind, duration: duration, priority: priority);
}

/// 没做成的轻提示：「[title]: 原因」。[error] 可以直接传捕获的异常。
void showErrorToast(BuildContext context, String title, Object error) =>
    showSnackBar(context, '$title: ${errorText(error)}',
        kind: ToastKind.error, duration: const Duration(seconds: 4));

/// 显示加载框，返回关闭它的函数。[message] 不传就只有转圈。
///
/// 对话框在根导航上，用页面的 context 调 Navigator.pop 在桌面会关掉页面本身。
/// 返回的函数只关这一个对话框，页面已经不在时也能调，重复调用无害。
VoidCallback showLoadingDialog(BuildContext context, {String? message}) {
  if (!context.mounted) return () {};

  final navigator = Navigator.of(context, rootNavigator: true);
  final route = tgDialogRoute<void>(
    context,
    barrierDismissible: false,
    builder: (context) =>
        PopScope(canPop: false, child: TgLoading(message: message)),
  );
  navigator.push(route);
  return () {
    if (!route.isActive) return;
    if (route.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  };
}

/// 加载框的样子：小圆角方块加转圈，下面可以有一行字。
class TgLoading extends StatelessWidget {
  const TgLoading({super.key, this.message});

  final String? message;

  @override
  Widget build(BuildContext context) {
    final mac = DesktopLayout.enabled;
    final cs = Theme.of(context).colorScheme;
    final message = this.message;
    final spinner = mac ? 24.0 : 30.0;
    return Center(
      child: Semantics(
        liveRegion: true,
        label: message == null ? _t('loading') : null,
        child: TgDialogPanel(
          radius: mac ? 14 : 18,
          child: ConstrainedBox(
            constraints: BoxConstraints(
                minWidth: mac ? 76 : 92,
                minHeight: mac ? 76 : 92,
                maxWidth: mac ? 200 : 220),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  SizedBox.square(
                    dimension: spinner,
                    child: CircularProgressIndicator(
                        strokeWidth: 2.5, color: cs.onSurfaceVariant),
                  ),
                  if (message != null) ...[
                    const SizedBox(height: 12),
                    Text(message,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: mac ? TgMac.text : 14,
                            height: 1.3,
                            letterSpacing: 0,
                            color: cs.onSurface)),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 显示错误对话框，只给必须看清楚的用，其他的用 [showErrorToast]。
/// [message] 可以直接传 `e.toString()`。
void showErrorDialog(BuildContext context, String title, String message) {
  if (!context.mounted) return;
  showTgDialog<void>(
    context,
    builder: (context) => TgDialog(
      title: title,
      content: Text(errorText(message)),
      actions: [
        TgDialogButton(_t('ok'), onPressed: () => Navigator.pop(context)),
      ],
    ),
  );
}

/// 显示确认对话框。[destructive] 是不能撤销的操作，按钮用红字。
///
/// [closeOn] 完成时对话框自己关掉，返回 null。
Future<bool?> showConfirmDialog(
  BuildContext context,
  String title,
  String message, {
  String? confirmText,
  String? cancelText,
  bool destructive = false,
  Future<void>? closeOn,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  final confirm = confirmText ?? _t('confirm');
  final cancel = cancelText ?? _t('cancel');
  final route = tgDialogRoute<bool>(
    context,
    builder: (context) => TgDialog(
      title: title,
      content: Text(message),
      actions: [
        TgDialogButton(confirm,
            destructive: destructive,
            onPressed: () => Navigator.pop(context, true)),
        TgDialogButton(cancel,
            autofocus: dialogFocusCancel(destructive),
            onPressed: () => Navigator.pop(context, false)),
      ],
    ),
  );
  closeOn?.then((_) {
    // 上面可能还有别的页面，只拿掉自己
    if (route.isActive) navigator.removeRoute(route);
  });
  return navigator.push(route);
}
