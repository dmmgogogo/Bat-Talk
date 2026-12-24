// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';

/// 行尾图标按钮的可点范围比图标大，行的右边距减去它，图标才贴着边线。
/// 按钮要用 [rowIconSize] 和 [rowIconDensity]。
double get rowIconInset => DesktopLayout.enabled ? 11 : 13;
double get rowIconSize => DesktopLayout.enabled ? 18 : 22;
VisualDensity get rowIconDensity =>
    DesktopLayout.enabled ? VisualDensity.compact : VisualDensity.standard;
