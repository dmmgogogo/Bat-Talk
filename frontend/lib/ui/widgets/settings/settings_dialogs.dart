import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../route_stack.dart';
import '../../../platform/desktop_caps.dart';
import '../../theme/tg_mac_metrics.dart';
import 'settings_list.dart';

/// 确认框：手机是 iOS 样式，电脑是居中的小对话框。确认返回 true。
/// [messages] 每项一段；[note] 是最后的小字补充。
Future<bool?> showSettingsConfirm(
  BuildContext context, {
  required String title,
  required List<String> messages,
  String? note,
  required String confirmText,
  required String cancelText,
  bool destructive = false,
}) {
  Widget body(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: DesktopLayout.enabled
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.center,
        children: [
          for (final (i, message) in messages.indexed)
            Padding(
              padding: EdgeInsets.only(top: i == 0 ? 0 : 10),
              child: Text(message),
            ),
          if (note != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                note,
                style: TextStyle(
                    fontSize: DesktopLayout.enabled ? TgMac.note : 12,
                    height: 1.4,
                    color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ),
        ],
      );
  return _show<bool>(
    context,
    (context) => _SettingsDialog(
      title: title,
      content: body(context),
      confirmText: confirmText,
      cancelText: cancelText,
      destructive: destructive,
      onConfirm: () => Navigator.pop(context, true),
    ),
  );
}

/// 输入框：确认返回输入的文字，取消返回 null。回车等于确认。
/// [mustEqual] 不为空时，输入与它完全一致才能确认（删除账号）。
Future<String?> showSettingsInput(
  BuildContext context, {
  required String title,
  String? message,
  String initial = '',
  String? placeholder,
  int? maxLength,
  String? mustEqual,
  required String confirmText,
  required String cancelText,
  bool destructive = false,
}) =>
    _show<String>(
      context,
      (_) => _InputDialog(
        title: title,
        message: message,
        initial: initial,
        placeholder: placeholder,
        maxLength: maxLength,
        mustEqual: mustEqual,
        confirmText: confirmText,
        cancelText: cancelText,
        destructive: destructive,
      ),
    );

/// 从底部弹出的选项（iOS 样式），返回选中项的值。只给手机用。
Future<T?> showSettingsActionSheet<T>(
  BuildContext context, {
  required List<(String label, T value)> actions,
  required String cancelText,
}) =>
    showCupertinoModalPopup<T>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        actions: [
          for (final (label, value) in actions)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context, value),
              child: Text(label),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          isDefaultAction: true,
          onPressed: () => Navigator.pop(context),
          child: Text(cancelText),
        ),
      ),
    );

Future<T?> _show<T>(BuildContext context, WidgetBuilder builder) =>
    DesktopLayout.enabled
        ? showDialog<T>(
            context: context,
            routeSettings: OwnedRoute.of(context),
            builder: builder)
        : showCupertinoDialog<T>(
            context: context, barrierDismissible: true, builder: builder);

class _SettingsDialog extends StatelessWidget {
  const _SettingsDialog({
    required this.title,
    required this.content,
    required this.confirmText,
    required this.cancelText,
    required this.destructive,
    required this.onConfirm,
    this.focusCancel = true,
  });

  final String title;
  final Widget content;
  final String confirmText;
  final String cancelText;
  final bool destructive;

  /// 为空时确认按钮不可用。
  final VoidCallback? onConfirm;

  /// 电脑上打开时焦点在取消上，误按回车不会执行。输入框自己要焦点时传 false。
  final bool focusCancel;

  @override
  Widget build(BuildContext context) {
    if (!DesktopLayout.enabled) {
      return CupertinoAlertDialog(
        title: Text(title),
        content: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: content,
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context),
            child: Text(cancelText),
          ),
          CupertinoDialogAction(
            isDefaultAction: !destructive,
            isDestructiveAction: destructive,
            onPressed: onConfirm,
            child: Text(confirmText),
          ),
        ],
      );
    }
    final cs = Theme.of(context).colorScheme;
    final shape =
        RoundedRectangleBorder(borderRadius: BorderRadius.circular(10));
    const padding = EdgeInsets.symmetric(horizontal: 16, vertical: 12);
    // 两侧留白加在里面，滚动条贴着对话框边
    const side = EdgeInsets.symmetric(horizontal: 22);
    return Dialog(
      backgroundColor: SettingsColors.card(context),
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(20),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(0, 20, 0, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: side,
                child: Text(title,
                    style: TextStyle(
                        fontSize: TgMac.dialogTitle,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface)),
              ),
              const SizedBox(height: 10),
              Flexible(
                child: SingleChildScrollView(
                  padding: side,
                  child: DefaultTextStyle.merge(
                    style: TextStyle(
                        fontSize: TgMac.text, height: 1.45, color: cs.onSurface),
                    child: content,
                  ),
                ),
              ),
              const SizedBox(height: 20),
              // 窄窗口、长文案时按钮自动换成上下排列
              Padding(
                padding: side,
                child: OverflowBar(
                  alignment: MainAxisAlignment.end,
                  overflowAlignment: OverflowBarAlignment.end,
                  spacing: 8,
                  overflowSpacing: 8,
                  children: [
                    TextButton(
                      autofocus: focusCancel,
                      onPressed: () => Navigator.pop(context),
                      style:
                          TextButton.styleFrom(shape: shape, padding: padding),
                      child: Text(cancelText),
                    ),
                    FilledButton(
                      onPressed: onConfirm,
                      style: FilledButton.styleFrom(
                        shape: shape,
                        padding: padding,
                        backgroundColor: destructive ? cs.error : null,
                        foregroundColor: destructive ? cs.onError : null,
                      ),
                      child: Text(confirmText),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InputDialog extends StatefulWidget {
  const _InputDialog({
    required this.title,
    required this.message,
    required this.initial,
    required this.placeholder,
    required this.maxLength,
    required this.mustEqual,
    required this.confirmText,
    required this.cancelText,
    required this.destructive,
  });

  final String title;
  final String? message;
  final String initial;
  final String? placeholder;
  final int? maxLength;
  final String? mustEqual;
  final String confirmText;
  final String cancelText;
  final bool destructive;

  @override
  State<_InputDialog> createState() => _InputDialogState();
}

class _InputDialogState extends State<_InputDialog> {
  late final _controller = TextEditingController(text: widget.initial)
    ..selection =
        TextSelection(baseOffset: 0, extentOffset: widget.initial.length);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool get _valid =>
      widget.mustEqual == null || _controller.text == widget.mustEqual;

  void _submit() {
    if (_valid) Navigator.pop(context, _controller.text);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final message = widget.message;
    final mac = DesktopLayout.enabled;
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, field) => _SettingsDialog(
        title: widget.title,
        confirmText: widget.confirmText,
        cancelText: widget.cancelText,
        destructive: widget.destructive,
        focusCancel: false,
        onConfirm: _valid ? _submit : null,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (message != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(message),
              ),
            field!,
          ],
        ),
      ),
      child: CupertinoTextField(
        controller: _controller,
        autofocus: true,
        placeholder: widget.placeholder,
        maxLength: widget.maxLength,
        padding:
            EdgeInsets.symmetric(horizontal: 10, vertical: mac ? 7 : 10),
        style: TextStyle(fontSize: mac ? TgMac.text : 16, color: cs.onSurface),
        cursorColor: cs.primary,
        decoration: BoxDecoration(
          color: cs.onSurface.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(mac ? 8 : 10),
        ),
        onSubmitted: (_) => _submit(),
      ),
    );
  }
}
