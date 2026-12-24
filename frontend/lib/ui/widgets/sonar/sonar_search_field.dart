// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';
import '../../theme/tg_metrics.dart';

/// 各处共用的搜索框，照 Telegram：胶囊形，没有内容时图标和「搜索」居中。
///
/// 两种模式：
/// - **只读跳转**：只传 [onTap]（不传 [controller]），点击进入独立搜索页（消息列表用）。
/// - **就地输入**：传 [controller] + [onChanged]，实时过滤当前列表（好友、新建对话用）。
class SonarSearchField extends StatefulWidget {
  static double get height => Tg.searchHeight;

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
  State<SonarSearchField> createState() => _SonarSearchFieldState();
}

class _SonarSearchFieldState extends State<SonarSearchField> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(_changed);
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _changed() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = TgColors.of(context);
    final controller = widget.controller;
    final style = TextStyle(
        fontSize: Tg.searchText, height: 1.2, letterSpacing: 0, color: colors.secondary);
    final icon =
        Icon(Icons.search, size: Tg.searchText + 5, color: colors.secondary);
    final idle =
        controller == null || (!_focus.hasFocus && controller.text.isEmpty);

    final box = Container(
      height: SonarSearchField.height,
      decoration: ShapeDecoration(
          color: DesktopLayout.enabled ? null : colors.field,
          shape: StadiumBorder(
              side: DesktopLayout.enabled
                  ? BorderSide(
                      color: cs.brightness == Brightness.light
                          ? const Color(0xFFEAEAEA)
                          : colors.glassBorder)
                  : BorderSide.none)),
      child: Stack(children: [
        if (idle)
          Center(
            child: ExcludeSemantics(
              excluding: controller != null,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                icon,
                const SizedBox(width: 6),
                Flexible(
                  child: Text(widget.hintText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style),
                ),
              ]),
            ),
          ),
        if (controller != null)
          Positioned.fill(
            child: Row(children: [
              const SizedBox(width: 12),
              if (!idle) ...[icon, const SizedBox(width: 6)],
              Expanded(
                child: Semantics(
                  label: widget.hintText,
                  child: TextField(
                    controller: controller,
                    focusNode: _focus,
                    onChanged: widget.onChanged,
                    autocorrect: false,
                    textInputAction: TextInputAction.search,
                    style: style.copyWith(color: cs.onSurface),
                    decoration: InputDecoration(
                      isDense: true,
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      // 占满整个高度，点哪里都能输入
                      contentPadding: EdgeInsets.symmetric(
                          vertical: (SonarSearchField.height -
                                  Tg.searchText * 1.2) /
                              2),
                    ),
                  ),
                ),
              ),
              if (widget.query.isNotEmpty)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onClear,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Icon(Icons.cancel, size: 18, color: colors.secondary),
                  ),
                )
              else
                const SizedBox(width: 12),
            ]),
          ),
      ]),
    );
    return controller != null
        ? box
        : Semantics(
            button: true,
            child: GestureDetector(onTap: widget.onTap, child: box));
  }
}
