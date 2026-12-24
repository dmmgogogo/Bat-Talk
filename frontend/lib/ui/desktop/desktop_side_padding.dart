// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math';

import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import '../theme/tg_mac_metrics.dart';

/// 推入右栏的列表页，内容的最大宽度。
const double kDesktopContentWidth = TgMac.contentWidth;

/// 栏宽超过 [kDesktopContentWidth] 时两侧各补的留白，让内容居中。手机恒为 0。
///
/// 加在列表的 padding 上而不是给列表限宽：滚动条留在栏边，鼠标在留白处也能滚动。
/// 两栏里的 MediaQuery 宽度是栏宽（DesktopShell）。
EdgeInsets desktopSidePadding(BuildContext context) => DesktopCaps.isDesktop
    ? EdgeInsets.symmetric(
        horizontal: max(
            0, (MediaQuery.sizeOf(context).width - kDesktopContentWidth) / 2))
    : EdgeInsets.zero;
