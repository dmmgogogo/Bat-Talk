import 'package:flutter/material.dart';

import '../ui/route_stack.dart';
import 'exceptions.dart';

/// 显示 SnackBar
void showSnackBar(BuildContext context, String message) {
  if (!context.mounted) return;
  
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(message),
      duration: const Duration(seconds: 2),
      behavior: SnackBarBehavior.floating,
    ),
  );
}

/// 显示加载对话框，返回关闭它的函数。
///
/// 对话框在根导航上，用页面的 context 调 Navigator.pop 在桌面会关掉页面本身。
/// 返回的函数只关这一个对话框，页面已经不在时也能调，重复调用无害。
VoidCallback showLoadingDialog(BuildContext context,
    {String message = '加载中...'}) {
  if (!context.mounted) return () {};

  final navigator = Navigator.of(context, rootNavigator: true);
  // 与 showDialog 相同，只是留下 route 供关闭时用
  final route = DialogRoute<void>(
    context: context,
    settings: OwnedRoute.of(context),
    barrierDismissible: false,
    barrierColor: DialogTheme.of(context).barrierColor ??
        Theme.of(context).dialogTheme.barrierColor ??
        Colors.black54,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: (context) => PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 16),
            Expanded(child: Text(message)),
          ],
        ),
      ),
    ),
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

/// 显示错误对话框。[message] 可以直接传 `e.toString()`。
void showErrorDialog(BuildContext context, String title, String message) {
  if (!context.mounted) return;
  
  showDialog(
    context: context,
    routeSettings: OwnedRoute.of(context),
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(errorText(message)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('确定'),
        ),
      ],
    ),
  );
}

/// 显示确认对话框
///
/// [closeOn] 完成时对话框自己关掉，返回 null。
Future<bool?> showConfirmDialog(
  BuildContext context,
  String title,
  String message, {
  String confirmText = '确定',
  String cancelText = '取消',
  Future<void>? closeOn,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  // 与 showDialog 相同，只是留下 route 供关闭时用
  final route = DialogRoute<bool>(
    context: context,
    settings: OwnedRoute.of(context),
    barrierColor: DialogTheme.of(context).barrierColor ?? Colors.black54,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(cancelText),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text(confirmText),
        ),
      ],
    ),
  );
  closeOn?.then((_) {
    // 上面可能还有别的页面，只拿掉自己
    if (route.isActive) navigator.removeRoute(route);
  });
  return navigator.push(route);
}
