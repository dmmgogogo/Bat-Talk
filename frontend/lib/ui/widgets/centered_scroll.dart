// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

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
