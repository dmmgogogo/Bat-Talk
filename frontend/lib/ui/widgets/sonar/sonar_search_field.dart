import 'package:flutter/material.dart';

/// 声呐皮肤统一搜索框：消息 / 好友 / 群组三处共用，保证高度与样式完全一致。
///
/// 两种模式：
/// - **只读跳转**：只传 [onTap]（不传 [controller]），点击进入独立搜索页（消息列表用）。
/// - **就地输入**：传 [controller] + [onChanged]，实时过滤当前列表（好友 / 群组用）。
class SonarSearchField extends StatelessWidget {
  /// 统一高度，三处共用，勿在调用处覆盖。
  static const double height = 38;

  final String hintText;

  /// 就地输入模式的控制器；为空则是只读跳转模式。
  final TextEditingController? controller;
  final ValueChanged<String>? onChanged;

  /// 只读跳转模式的点击回调。
  final VoidCallback? onTap;

  /// 当前查询词（非空时显示清除按钮）。仅就地输入模式有意义。
  final String query;
  final VoidCallback? onClear;

  const SonarSearchField({
    super.key,
    required this.hintText,
    this.controller,
    this.onChanged,
    this.onTap,
    this.query = '',
    this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isInput = controller != null;

    final content = Row(
      children: [
        Icon(Icons.search, size: 19, color: cs.onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(
          child: isInput
              ? TextField(
                  controller: controller,
                  onChanged: onChanged,
                  style: TextStyle(fontSize: 14, color: cs.onSurface),
                  decoration: InputDecoration(
                    hintText: hintText,
                    hintStyle:
                        TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
                    isDense: true,
                    filled: false,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    contentPadding: EdgeInsets.zero,
                  ),
                )
              : Text(
                  hintText,
                  style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
                ),
        ),
        if (isInput && query.isNotEmpty)
          GestureDetector(
            onTap: onClear,
            child: Icon(Icons.close, size: 18, color: cs.onSurfaceVariant),
          ),
      ],
    );

    final box = Container(
      height: height,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: content,
    );

    return isInput ? box : GestureDetector(onTap: onTap, child: box);
  }
}
