// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import '../../theme/app_skin.dart';

/// 「机器信息」等宽族：仅用于时间、时长、人数、安全码等纯数字/拉丁。
/// 正文与 CJK/emoji 一律走系统默认字体（不设自定义正文字体，避免缺字）。
const String kSonarMono = 'IBM Plex Mono';

/// 当前是否处于声呐皮肤。结构性 sonar 分支统一用它判定，非 sonar 走原有实现。
bool isSonarSkin(BuildContext context) =>
    Theme.of(context).extension<SkinMeta>()?.kind == SkinKind.sonar;

/// 生成一段「机器信息」等宽文本样式（仅在 sonar 下调用有意义）。
TextStyle sonarMono(
  BuildContext context, {
  double fontSize = 11,
  Color? color,
  FontWeight fontWeight = FontWeight.w400,
  double? letterSpacing,
}) {
  return TextStyle(
    fontFamily: kSonarMono,
    fontSize: fontSize,
    fontWeight: fontWeight,
    letterSpacing: letterSpacing,
    color: color ?? Theme.of(context).colorScheme.onSurfaceVariant,
  );
}
