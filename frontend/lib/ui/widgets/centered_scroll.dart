import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';

/// 窄内容居中，放不下时滚动。滚动区域铺满可用宽度，滚动条贴着窗口边，
/// 不会出现在内容旁边。
class CenteredScroll extends StatelessWidget {
  const CenteredScroll({
    super.key,
    required this.padding,
    required this.maxWidth,
    required this.child,
  });

  final EdgeInsets padding;

  /// 内容的最大宽度，不含 [padding]。
  final double maxWidth;
  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) => SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(
              child: Padding(
                padding: padding,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxWidth),
                  child: child,
                ),
              ),
            ),
          ),
        ),
      );
}

/// AlertDialog 的内容能滚动时，两个一起用：右边的留白从对话框挪到滚动内容里，
/// 滚动条贴着对话框边，不压在文字上。手机上都是 null，保持默认。
EdgeInsets? get dialogContentPadding => DesktopLayout.enabled
    ? const EdgeInsets.fromLTRB(24, 16, 0, 24)
    : null;
EdgeInsets? get dialogScrollPadding =>
    DesktopLayout.enabled ? const EdgeInsets.only(right: 24) : null;
