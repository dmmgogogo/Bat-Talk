import 'package:flutter/material.dart';
import '../../theme/app_skin.dart';

/// 声呐皮肤专用字体族（拉丁/数字）。中文由主题 fontFamilyFallback 交回 PingFang。
const String kSonarSans = 'IBM Plex Sans';

/// 「机器信息」等宽族：仅用于时间、时长、人数、版本号等确定性数据。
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
