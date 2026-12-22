import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import 'sonar/sonar_support.dart';

/// 聊天、联系人、通话三个列表页共用的左右边线：标题、搜索框、头像、时间都贴着它。
double listSide(BuildContext context) =>
    isSonarSkin(context) && !DesktopLayout.enabled ? 24 : 16;

/// 行尾图标按钮的可点范围比图标大，行的右边距减去它，图标才贴着边线。
/// 按钮要用 [rowIconSize] 和 [rowIconDensity]。
double get rowIconInset => DesktopLayout.enabled ? 11 : 13;
double get rowIconSize => DesktopLayout.enabled ? 18 : 22;
VisualDensity get rowIconDensity =>
    DesktopLayout.enabled ? VisualDensity.compact : VisualDensity.standard;
