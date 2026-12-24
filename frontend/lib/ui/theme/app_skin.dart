// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import 'tg_mac_metrics.dart';

enum SkinKind {
  modernBusiness,
  cream,
  graphitePurple,
  sonar,
}

class SkinMeta extends ThemeExtension<SkinMeta> {
  final SkinKind kind;

  const SkinMeta({required this.kind});

  @override
  SkinMeta copyWith({SkinKind? kind}) {
    return SkinMeta(kind: kind ?? this.kind);
  }

  @override
  SkinMeta lerp(covariant ThemeExtension<SkinMeta>? other, double t) {
    if (other is! SkinMeta) return this;
    return t < 0.5 ? this : other;
  }
}

class AppSkin {
  // Cream skin constants（奶油纸 · 松绿，浅色）
  static const Color _crBg = Color(0xFFF3F1EA); // 奶油纸背景
  static const Color _crSurface = Color(0xFFFBF9F3); // 暖奶油白（卡片/对方气泡/导航）
  static const Color _crSurfaceHigh = Color(0xFFEAE7DD); // 高一档（输入框填充）
  static const Color _crPrimary = Color(0xFF234034); // 松绿
  static const Color _crSecondary = Color(0xFFC8893A); // 琥珀点缀
  static const Color _crOnPrimary = Color(0xFFEAF0EC);
  static const Color _crText = Color(0xFF26241F); // 深暖灰近黑
  static const Color _crMuted = Color(0xFF6E6B61); // 次要文字（达 AA）
  static const Color _crOutline = Color(0xFFB8B2A2);
  static const Color _crOutlineVariant = Color(0xFFDED9CC);
  static const Color _crError = Color(0xFFB23A28);

  // Graphite Purple skin constants（石墨黑 · 宝紫，暗色）
  static const Color _gpBg = Color(0xFF161720); // 石墨黑背景
  static const Color _gpSurface = Color(0xFF1E2030); // 表面（导航/AppBar）
  static const Color _gpSurfaceHigh = Color(0xFF262834); // 高一档（对方气泡/卡片）
  static const Color _gpPrimary = Color(0xFF6A5AE0); // 宝紫
  static const Color _gpSecondary = Color(0xFF9F8FFF); // 亮紫点缀
  static const Color _gpOnPrimary = Color(0xFFF1EFFD);
  static const Color _gpText = Color(0xFFECEDF4);
  static const Color _gpMuted = Color(0xFF9296A8); // 次要文字（达 AA）
  static const Color _gpOutline = Color(0xFF3A3D4E);
  static const Color _gpOutlineVariant = Color(0xFF2E3040);
  static const Color _gpError = Color(0xFFF2807A);

  // Modern Business skin constants
  static const Color _mbBg = Color(0xFFF0F3F7);
  static const Color _mbSurface = Color(0xFFFFFFFF);
  static const Color _mbSurfaceHigh = Color(0xFFEBF0F7);
  static const Color _mbPrimary = Color(0xFF1D4ED8);
  static const Color _mbSecondary = Color(0xFF2563EB);
  static const Color _mbOnPrimary = Color(0xFFFFFFFF);
  static const Color _mbText = Color(0xFF0F172A);
  static const Color _mbMuted = Color(0xFF64748B);
  static const Color _mbOutline = Color(0xFF94A3B8);
  static const Color _mbOutlineVariant = Color(0xFFCBD5E1);
  static const Color _mbError = Color(0xFFDC2626);

  static const Color _mbDarkBg = Color(0xFF111318);
  static const Color _mbDarkSurface = Color(0xFF1A1F2E);
  static const Color _mbDarkSurfaceHigh = Color(0xFF232B3E);
  static const Color _mbDarkPrimary = Color(0xFF3B82F6);
  static const Color _mbDarkSecondary = Color(0xFF60A5FA);
  static const Color _mbDarkText = Color(0xFFE2E8F6);
  static const Color _mbDarkMuted = Color(0xFF94A3B8);
  static const Color _mbDarkOutline = Color(0xFF4A5568);
  static const Color _mbDarkOutlineVariant = Color(0xFF2D3748);
  static const Color _mbDarkError = Color(0xFFF87171);

  // Sonar skin constants（声呐 · 暖版）—— 暗色为主，另配同名浅色，跟随系统。
  // 数值取自设计稿 COLOR TOKENS。
  static const Color _snBg = Color(0xFF0A0E12); // scaffold
  static const Color _snSurface = Color(0xFF10151B); // surface（药丸底栏/输入栏）
  static const Color _snSurfaceHigh = Color(0xFF151C24); // elevated（对方气泡/卡片）
  static const Color _snOutline = Color(0xFF1E2833); // 1px 实色分隔
  static const Color _snText = Color(0xFFE8EEF3);
  static const Color _snMuted = Color(0xFF79899A);
  static const Color _snPrimary = Color(0xFF3DDC97); // 声呐绿
  static const Color _snSecondary = Color(0xFF7AE0FF); // 回声青
  static const Color _snError = Color(0xFFFF6B6B);

  static const Color _snLightBg = Color(0xFFF5F7F8);
  static const Color _snLightSurface = Color(0xFFFFFFFF);
  static const Color _snLightSurfaceHigh = Color(0xFFE9EDF0);
  static const Color _snLightOutline = Color(0xFFD5DBE0);
  static const Color _snLightText = Color(0xFF0A0E12);
  static const Color _snLightMuted = Color(0xFF5C6B78);
  static const Color _snLightPrimary = Color(0xFF00966A);
  static const Color _snLightSecondary = Color(0xFF0284A8);
  static const Color _snLightError = Color(0xFFD14343);

  // sonar 暖版：暖米底 + 琥珀/陶土，固定亮色。
  static const Color _swBg = Color(0xFFFBF6EF);
  static const Color _swSurface = Color(0xFFFFFFFF);
  static const Color _swSurfaceHigh = Color(0xFFF3E9DC);
  static const Color _swOutline = Color(0xFFE4D5C3);
  static const Color _swText = Color(0xFF241A12);
  static const Color _swMuted = Color(0xFF7C6A58);
  // 暖色 primary 同时用作正文级前景（赞助卡标题、徽章文字），
  // 需在 _swBg 上满足 WCAG AA 4.5:1，故取深一档的琥珀棕（约 5:1）。
  static const Color _swPrimary = Color(0xFF8F5216);
  static const Color _swSecondary = Color(0xFF8C5A3C);
  static const Color _swError = Color(0xFFC0392B);

  // sonar 午夜版：午夜蓝黑底 + 冷蓝/夜紫，固定暗色。
  static const Color _smBg = Color(0xFF070A12);
  static const Color _smSurface = Color(0xFF0D1220);
  static const Color _smSurfaceHigh = Color(0xFF141B2D);
  static const Color _smOutline = Color(0xFF1E2740);
  static const Color _smText = Color(0xFFE4EAF6);
  static const Color _smMuted = Color(0xFF7A88A6);
  static const Color _smPrimary = Color(0xFF5AA9FF);
  static const Color _smSecondary = Color(0xFF9D8CFF);
  static const Color _smError = Color(0xFFFF6B6B);

  // 经典蓝：参照 Telegram 浅色配色——白底、单一蓝色强调、聊天区浅灰蓝底，
  // 发出气泡浅绿、收到气泡纯白，不加描边，只靠极淡投影分层。固定亮色。
  static const Color _cbBg = Color(0xFFFFFFFF);
  static const Color _cbSurface = Color(0xFFFFFFFF);
  static const Color _cbSurfaceHigh = Color(0xFFF1F2F4); // 搜索框/输入框填充
  static const Color _cbOutline = Color(0xFFDADCE0);
  static const Color _cbOutlineVariant = Color(0xFFECEDF0);
  static const Color _cbText = Color(0xFF000000);
  static const Color _cbMuted = Color(0xFF707579);
  // 强调色也用作文字（在线状态、链接、选中标签），取深一档的蓝以接近 AA。
  static const Color _cbPrimary = Color(0xFF0088FF);

  /// 电脑上的主色，量自 Telegram Mac 版，比手机的柔和。
  static const Color _cbMacPrimary = Color(0xFF2481CC);
  static const Color _cbSecondary = Color(0xFF0070D6);
  static const Color _cbError = Color(0xFFE53935);
  static const Color _cbChatBg = Color(0xFFE6EBEE); // 聊天区底色
  static const Color _cbSentBubble = Color(0xFFEEFFDE);
  static const Color _cbSentMeta = Color(0xFF3D9A3C); // 发出气泡的时间与已读勾
  static const List<BoxShadow> _cbBubbleShadow = [
    BoxShadow(color: Color(0x2610232F), blurRadius: 2, offset: Offset(0, 1)),
  ];

  static const List<Color> _avatarPalette = [
    Color(0xFF4A90E2),
    Color(0xFF50BFA5),
    Color(0xFFF5A623),
    Color(0xFFE96B8A),
    Color(0xFF8B7CF6),
    Color(0xFF5BB0F7),
    Color(0xFF7CCB5A),
    Color(0xFFF08A5D),
  ];

  // Telegram 的 7 组头像渐变（上浅下深），声呐版式的字母头像用这一套。
  static const List<List<Color>> _avatarGradients = [
    [Color(0xFFFF885E), Color(0xFFFF516A)], // 红
    [Color(0xFFFFCD6A), Color(0xFFFFA85C)], // 橙
    [Color(0xFF82B1FF), Color(0xFF665FFF)], // 紫
    [Color(0xFFA0DE7E), Color(0xFF54CB68)], // 绿
    [Color(0xFF53EDD6), Color(0xFF28C9B7)], // 青
    [Color(0xFF72D5FD), Color(0xFF2A9EF1)], // 蓝
    [Color(0xFFE0A2F3), Color(0xFFD669ED)], // 粉
  ];

  static int _seedHash(String seed) {
    var hash = 0;
    for (final unit in seed.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return hash;
  }

  static Color avatarColorFromSeed(String seed) {
    if (seed.isEmpty) return _avatarPalette.first;
    return _avatarPalette[_seedHash(seed) % _avatarPalette.length];
  }

  /// 按 seed 取一组头像渐变色 [上, 下]；同一 seed 在各处颜色一致。
  static List<Color> avatarGradientFromSeed(String seed) =>
      _avatarGradients[_seedHash(seed) % _avatarGradients.length];

  static Color avatarForegroundColor(Color backgroundColor) {
    final brightness = ThemeData.estimateBrightnessForColor(backgroundColor);
    return brightness == Brightness.dark
        ? Colors.white
        : const Color(0xFF0B1220);
  }

  static TextStyle avatarMonogramStyle({double? fontSize}) {
    return TextStyle(
      color: Colors.white,
      fontSize: fontSize,
      fontWeight: FontWeight.w700,
      shadows: const [
        Shadow(
          color: Color(0x660B1220),
          offset: Offset(-0.35, 0),
          blurRadius: 0.6,
        ),
        Shadow(
          color: Color(0x660B1220),
          offset: Offset(0.35, 0),
          blurRadius: 0.6,
        ),
        Shadow(
          color: Color(0x660B1220),
          offset: Offset(0, -0.35),
          blurRadius: 0.6,
        ),
        Shadow(
          color: Color(0x660B1220),
          offset: Offset(0, 0.35),
          blurRadius: 0.6,
        ),
      ],
    );
  }

  static ThemeData modernBusinessLightTheme() {
    const colorScheme = ColorScheme(
      brightness: Brightness.light,
      primary: _mbPrimary,
      onPrimary: _mbOnPrimary,
      primaryContainer: Color(0xFFDBEAFE),
      onPrimaryContainer: Color(0xFF1E3A8A),
      secondary: _mbSecondary,
      onSecondary: _mbOnPrimary,
      secondaryContainer: Color(0xFFEFF6FF),
      onSecondaryContainer: Color(0xFF1D4ED8),
      error: _mbError,
      onError: Color(0xFFFFFFFF),
      errorContainer: Color(0xFFFEE2E2),
      onErrorContainer: Color(0xFF991B1B),
      surface: _mbSurface,
      onSurface: _mbText,
      surfaceContainerHighest: _mbSurfaceHigh,
      onSurfaceVariant: _mbMuted,
      outline: _mbOutline,
      outlineVariant: _mbOutlineVariant,
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: Color(0xFF1E293B),
      onInverseSurface: Color(0xFFF8FAFC),
      inversePrimary: Color(0xFF60A5FA),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: _mbBg,
      fontFamily: 'Avenir Next',
      appBarTheme: const AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: _mbSurface,
        foregroundColor: _mbText,
        shadowColor: Colors.transparent,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: _mbSurface,
        indicatorColor: _mbPrimary.withValues(alpha: 0.12),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            color: selected ? _mbPrimary : _mbMuted,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          return IconThemeData(
            color: states.contains(WidgetState.selected) ? _mbPrimary : _mbMuted,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: const Color(0xFF1E293B),
        contentTextStyle: const TextStyle(color: Color(0xFFF8FAFC)),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: _mbSurfaceHigh,
        hintStyle: const TextStyle(color: _mbMuted),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide(color: _mbOutlineVariant.withValues(alpha: 0.6)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide(color: _mbOutlineVariant.withValues(alpha: 0.6)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: const BorderSide(color: _mbPrimary, width: 1.5),
        ),
      ),
      cardTheme: CardThemeData(
        color: _mbSurface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: _mbOutlineVariant.withValues(alpha: 0.7)),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: _mbOutlineVariant.withValues(alpha: 0.5),
        thickness: 0.5,
      ),
      extensions: const <ThemeExtension<dynamic>>[
        SkinMeta(kind: SkinKind.modernBusiness),
        ChatBubbleMeta(
          sentBgColor: _mbPrimary,
          sentTextColor: Color(0xFFFFFFFF),
          sentMetaColor: Color(0xB3FFFFFF),
          receivedBgColor: _mbSurface,
          receivedTextColor: _mbText,
          receivedMetaColor: _mbMuted,
          receivedBorderColor: _mbOutlineVariant,
        ),
      ],
    );
  }

  static ThemeData modernBusinessDarkTheme() {
    const colorScheme = ColorScheme(
      brightness: Brightness.dark,
      primary: _mbDarkPrimary,
      onPrimary: Colors.white,
      primaryContainer: Color(0xFF1E3A8A),
      onPrimaryContainer: Color(0xFFDBEAFE),
      secondary: _mbDarkSecondary,
      onSecondary: Color(0xFF1E3A8A),
      secondaryContainer: Color(0xFF1D4ED8),
      onSecondaryContainer: Color(0xFFDBEAFE),
      error: _mbDarkError,
      onError: Color(0xFF7F1D1D),
      errorContainer: Color(0xFF991B1B),
      onErrorContainer: Color(0xFFFEE2E2),
      surface: _mbDarkSurface,
      onSurface: _mbDarkText,
      surfaceContainerHighest: _mbDarkSurfaceHigh,
      onSurfaceVariant: _mbDarkMuted,
      outline: _mbDarkOutline,
      outlineVariant: _mbDarkOutlineVariant,
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: Color(0xFFE2E8F6),
      onInverseSurface: Color(0xFF1A1F2E),
      inversePrimary: Color(0xFF1D4ED8),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: _mbDarkBg,
      fontFamily: 'Avenir Next',
      appBarTheme: const AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: _mbDarkSurface,
        foregroundColor: _mbDarkText,
        shadowColor: Colors.transparent,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: _mbDarkSurface,
        indicatorColor: _mbDarkPrimary.withValues(alpha: 0.18),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            color: selected ? _mbDarkPrimary : _mbDarkMuted,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          return IconThemeData(
            color: states.contains(WidgetState.selected) ? _mbDarkPrimary : _mbDarkMuted,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: _mbDarkSurfaceHigh,
        contentTextStyle: const TextStyle(color: _mbDarkText),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: _mbDarkSurfaceHigh,
        hintStyle: const TextStyle(color: _mbDarkMuted),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide(color: _mbDarkOutlineVariant.withValues(alpha: 0.7)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide(color: _mbDarkOutlineVariant.withValues(alpha: 0.7)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: const BorderSide(color: _mbDarkPrimary, width: 1.5),
        ),
      ),
      cardTheme: CardThemeData(
        color: _mbDarkSurfaceHigh,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: _mbDarkOutlineVariant.withValues(alpha: 0.8)),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: _mbDarkOutlineVariant.withValues(alpha: 0.6),
        thickness: 0.5,
      ),
      extensions: const <ThemeExtension<dynamic>>[
        SkinMeta(kind: SkinKind.modernBusiness),
        ChatBubbleMeta(
          sentBgColor: Color(0xFF2563EB),
          sentTextColor: Color(0xFFFFFFFF),
          sentMetaColor: Color(0xA6FFFFFF),
          receivedBgColor: _mbDarkSurfaceHigh,
          receivedTextColor: _mbDarkText,
          receivedMetaColor: Color(0xFF6B7A99),
          receivedBorderColor: _mbDarkOutlineVariant,
        ),
      ],
    );
  }

  static ThemeData creamTheme() {
    const colorScheme = ColorScheme(
      brightness: Brightness.light,
      primary: _crPrimary,
      onPrimary: _crOnPrimary,
      primaryContainer: Color(0xFFD8E2DA),
      onPrimaryContainer: Color(0xFF152A21),
      secondary: _crSecondary,
      onSecondary: Color(0xFF3A2608),
      secondaryContainer: Color(0xFFF3E6D0),
      onSecondaryContainer: Color(0xFF5C3D14),
      error: _crError,
      onError: Color(0xFFFFFFFF),
      errorContainer: Color(0xFFF6DAD3),
      onErrorContainer: Color(0xFF5C1B11),
      surface: _crSurface,
      onSurface: _crText,
      surfaceContainerHighest: _crSurfaceHigh,
      onSurfaceVariant: _crMuted,
      outline: _crOutline,
      outlineVariant: _crOutlineVariant,
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: Color(0xFF33312B),
      onInverseSurface: Color(0xFFF3F1EA),
      inversePrimary: Color(0xFF8FB6A4),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: _crBg,
      fontFamily: 'Avenir Next',
      appBarTheme: const AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: _crBg,
        foregroundColor: _crText,
        shadowColor: Colors.transparent,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: _crSurface,
        indicatorColor: _crPrimary.withValues(alpha: 0.12),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            color: selected ? _crPrimary : _crMuted,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          return IconThemeData(
            color: states.contains(WidgetState.selected) ? _crPrimary : _crMuted,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: const Color(0xFF33312B),
        contentTextStyle: const TextStyle(color: Color(0xFFF3F1EA)),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: _crSurfaceHigh,
        hintStyle: const TextStyle(color: _crMuted),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide(color: _crOutlineVariant.withValues(alpha: 0.7)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide(color: _crOutlineVariant.withValues(alpha: 0.7)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: const BorderSide(color: _crPrimary, width: 1.5),
        ),
      ),
      cardTheme: CardThemeData(
        color: _crSurface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: _crOutlineVariant.withValues(alpha: 0.8)),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: _crOutlineVariant.withValues(alpha: 0.6),
        thickness: 0.5,
      ),
      extensions: <ThemeExtension<dynamic>>[
        const SkinMeta(kind: SkinKind.cream),
        ChatBubbleMeta(
          sentBgColor: _crPrimary,
          sentTextColor: _crOnPrimary,
          sentMetaColor: const Color(0xFFAFC6BA),
          receivedBgColor: _crSurface,
          receivedTextColor: _crText,
          receivedMetaColor: const Color(0xFF8A8578),
          receivedBorderColor: const Color(0xFFE5E2D8),
          sentShadow: [
            BoxShadow(
              color: _crPrimary.withValues(alpha: 0.22),
              blurRadius: 14,
              offset: const Offset(0, 4),
            ),
          ],
          receivedShadow: const [
            BoxShadow(
              color: Color(0x0F28281E),
              blurRadius: 16,
              offset: Offset(0, 6),
            ),
            BoxShadow(
              color: Color(0x0A28281E),
              blurRadius: 2,
              offset: Offset(0, 1),
            ),
          ],
        ),
      ],
    );
  }

  static ThemeData graphitePurpleTheme() {
    const colorScheme = ColorScheme(
      brightness: Brightness.dark,
      primary: _gpPrimary,
      onPrimary: _gpOnPrimary,
      primaryContainer: Color(0xFF3A329C),
      onPrimaryContainer: Color(0xFFE4DFFB),
      secondary: _gpSecondary,
      onSecondary: Color(0xFF241B52),
      secondaryContainer: Color(0xFF332B6B),
      onSecondaryContainer: Color(0xFFE4DFFB),
      error: _gpError,
      onError: Color(0xFF45110E),
      errorContainer: Color(0xFF66201B),
      onErrorContainer: Color(0xFFFBD9D6),
      surface: _gpSurface,
      onSurface: _gpText,
      surfaceContainerHighest: _gpSurfaceHigh,
      onSurfaceVariant: _gpMuted,
      outline: _gpOutline,
      outlineVariant: _gpOutlineVariant,
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: Color(0xFFE4E4EC),
      onInverseSurface: Color(0xFF1E2030),
      inversePrimary: Color(0xFF4A3DBE),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: _gpBg,
      fontFamily: 'Avenir Next',
      appBarTheme: const AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: _gpBg,
        foregroundColor: _gpText,
        shadowColor: Colors.transparent,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: _gpSurface,
        indicatorColor: _gpPrimary.withValues(alpha: 0.24),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            color: selected ? _gpSecondary : _gpMuted,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          return IconThemeData(
            color: states.contains(WidgetState.selected)
                ? _gpSecondary
                : _gpMuted,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: _gpSurfaceHigh,
        contentTextStyle: const TextStyle(color: _gpText),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: _gpSurfaceHigh,
        hintStyle: const TextStyle(color: _gpMuted),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide(color: _gpOutlineVariant.withValues(alpha: 0.8)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide(color: _gpOutlineVariant.withValues(alpha: 0.8)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: const BorderSide(color: _gpPrimary, width: 1.5),
        ),
      ),
      cardTheme: CardThemeData(
        color: _gpSurfaceHigh,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: _gpOutlineVariant.withValues(alpha: 0.9)),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: _gpOutlineVariant.withValues(alpha: 0.7),
        thickness: 0.5,
      ),
      extensions: <ThemeExtension<dynamic>>[
        const SkinMeta(kind: SkinKind.graphitePurple),
        ChatBubbleMeta(
          sentBgColor: _gpPrimary,
          sentTextColor: _gpOnPrimary,
          sentMetaColor: const Color(0xFFCBC2FA),
          receivedBgColor: _gpSurfaceHigh,
          receivedTextColor: const Color(0xFFE6E7EE),
          receivedMetaColor: const Color(0xFF8A8D9C),
          receivedBorderColor: const Color(0xFF2E3040),
          sentShadow: [
            BoxShadow(
              color: _gpPrimary.withValues(alpha: 0.40),
              blurRadius: 18,
              offset: const Offset(0, 4),
            ),
          ],
          receivedShadow: const [
            BoxShadow(
              color: Color(0x40000000),
              blurRadius: 12,
              offset: Offset(0, 4),
            ),
          ],
        ),
      ],
    );
  }

  // 注意：sonar 版式共有四套主题——这里的亮/暗两套是手写的，
  // 暖版/午夜版走 _sonarVariantTheme()。改动 sonar 版式（如新增 textTheme）需三处同步。
  static ThemeData sonarDarkTheme() {
    const colorScheme = ColorScheme(
      brightness: Brightness.dark,
      primary: _snPrimary,
      onPrimary: _snBg,
      primaryContainer: Color(0xFF123128),
      onPrimaryContainer: Color(0xFFB8F2D8),
      secondary: _snSecondary,
      onSecondary: Color(0xFF06222B),
      secondaryContainer: Color(0xFF123039),
      onSecondaryContainer: Color(0xFFBDEBFB),
      error: _snError,
      onError: Color(0xFF2A0E0E),
      errorContainer: Color(0xFF5A1F1F),
      onErrorContainer: Color(0xFFFFD9D9),
      surface: _snSurface,
      onSurface: _snText,
      surfaceContainerHighest: _snSurfaceHigh,
      onSurfaceVariant: _snMuted,
      outline: _snOutline,
      outlineVariant: Color(0xFF172029),
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: _snText,
      onInverseSurface: _snBg,
      inversePrimary: _snLightPrimary,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: _snBg,
      // 正文用系统默认字体：CJK/日文假名/emoji 全走系统兜底，避免自定义
      // 字体+显式 fallback 造成假名/emoji 缺字。机器信息仍用 IBM Plex Mono（见 sonarMono）。
      appBarTheme: const AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: _snBg,
        foregroundColor: _snText,
        shadowColor: Colors.transparent,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: _snSurface,
        indicatorColor: _snPrimary.withValues(alpha: 0.16),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            color: selected ? _snPrimary : _snMuted,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          return IconThemeData(
            color: states.contains(WidgetState.selected) ? _snPrimary : _snMuted,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: _snSurfaceHigh,
        contentTextStyle: const TextStyle(color: _snText),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: _snSurfaceHigh,
        hintStyle: const TextStyle(color: _snMuted),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: _snOutline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: _snOutline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: _snPrimary, width: 1.5),
        ),
      ),
      cardTheme: CardThemeData(
        color: _snSurfaceHigh,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: _snOutline),
        ),
      ),
      dividerTheme: const DividerThemeData(
        color: _snOutline,
        thickness: 1,
      ),
      extensions: <ThemeExtension<dynamic>>[
        const SkinMeta(kind: SkinKind.sonar),
        ChatBubbleMeta(
          sentBgColor: _snPrimary.withValues(alpha: 0.10),
          sentBorderColor: _snPrimary.withValues(alpha: 0.26),
          sentTextColor: _snText,
          sentMetaColor: _snMuted,
          receivedBgColor: _snSurfaceHigh,
          receivedTextColor: _snText,
          receivedMetaColor: _snMuted,
          receivedBorderColor: _snOutline,
        ),
      ],
    );
  }

  static ThemeData sonarLightTheme() {
    const colorScheme = ColorScheme(
      brightness: Brightness.light,
      primary: _snLightPrimary,
      onPrimary: _snLightBg,
      primaryContainer: Color(0xFFD3E9E1),
      onPrimaryContainer: Color(0xFF06231A),
      secondary: _snLightSecondary,
      onSecondary: Color(0xFFFFFFFF),
      secondaryContainer: Color(0xFFD3EBF3),
      onSecondaryContainer: Color(0xFF03303E),
      error: _snLightError,
      onError: Color(0xFFFFFFFF),
      errorContainer: Color(0xFFF6DAD3),
      onErrorContainer: Color(0xFF5C1B11),
      surface: _snLightSurface,
      onSurface: _snLightText,
      surfaceContainerHighest: _snLightSurfaceHigh,
      onSurfaceVariant: _snLightMuted,
      outline: _snLightOutline,
      outlineVariant: Color(0xFFE1E6EA),
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: _snLightText,
      onInverseSurface: _snLightBg,
      inversePrimary: _snPrimary,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: _snLightBg,
      // 正文用系统默认字体：CJK/日文假名/emoji 全走系统兜底，避免自定义
      // 字体+显式 fallback 造成假名/emoji 缺字。机器信息仍用 IBM Plex Mono（见 sonarMono）。
      appBarTheme: const AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: _snLightBg,
        foregroundColor: _snLightText,
        shadowColor: Colors.transparent,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: _snLightSurface,
        indicatorColor: _snLightPrimary.withValues(alpha: 0.12),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            color: selected ? _snLightPrimary : _snLightMuted,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          return IconThemeData(
            color: states.contains(WidgetState.selected)
                ? _snLightPrimary
                : _snLightMuted,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: _snLightText,
        contentTextStyle: const TextStyle(color: _snLightBg),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: _snLightSurfaceHigh,
        hintStyle: const TextStyle(color: _snLightMuted),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: _snLightOutline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: _snLightOutline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: _snLightPrimary, width: 1.5),
        ),
      ),
      cardTheme: CardThemeData(
        color: _snLightSurface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: _snLightOutline),
        ),
      ),
      dividerTheme: const DividerThemeData(
        color: _snLightOutline,
        thickness: 1,
      ),
      extensions: <ThemeExtension<dynamic>>[
        const SkinMeta(kind: SkinKind.sonar),
        ChatBubbleMeta(
          sentBgColor: _snLightPrimary.withValues(alpha: 0.10),
          sentBorderColor: _snLightPrimary.withValues(alpha: 0.26),
          sentTextColor: _snLightText,
          sentMetaColor: _snLightMuted,
          receivedBgColor: _snLightSurfaceHigh,
          receivedTextColor: _snLightText,
          receivedMetaColor: _snLightMuted,
          receivedBorderColor: _snLightOutline,
        ),
      ],
    );
  }

  /// sonar 暖版：版式同 sonar，暖米底 + 琥珀主色，不跟随系统明暗。
  static ThemeData sonarWarmTheme() => _sonarVariantTheme(
        brightness: Brightness.light,
        bg: _swBg,
        surface: _swSurface,
        surfaceHigh: _swSurfaceHigh,
        outline: _swOutline,
        outlineVariant: const Color(0xFFEFE3D5),
        text: _swText,
        muted: _swMuted,
        primary: _swPrimary,
        onPrimary: const Color(0xFFFFFFFF),
        primaryContainer: const Color(0xFFF3DFC8),
        onPrimaryContainer: const Color(0xFF3A2410),
        secondary: _swSecondary,
        onSecondary: const Color(0xFFFFFFFF),
        secondaryContainer: const Color(0xFFEFDDD1),
        onSecondaryContainer: const Color(0xFF3A2013),
        error: _swError,
        onError: const Color(0xFFFFFFFF),
        errorContainer: const Color(0xFFF6DAD3),
        onErrorContainer: const Color(0xFF5C1B11),
        inversePrimary: _smPrimary,
      );

  /// sonar 午夜版：版式同 sonar，午夜蓝黑底 + 冷蓝主色，不跟随系统明暗。
  static ThemeData sonarMidnightTheme() => _sonarVariantTheme(
        brightness: Brightness.dark,
        bg: _smBg,
        surface: _smSurface,
        surfaceHigh: _smSurfaceHigh,
        outline: _smOutline,
        outlineVariant: const Color(0xFF161E33),
        text: _smText,
        muted: _smMuted,
        primary: _smPrimary,
        onPrimary: const Color(0xFF06101F),
        primaryContainer: const Color(0xFF10294A),
        onPrimaryContainer: const Color(0xFFCBE2FF),
        secondary: _smSecondary,
        onSecondary: const Color(0xFF120E2A),
        secondaryContainer: const Color(0xFF221E4A),
        onSecondaryContainer: const Color(0xFFDDD6FF),
        error: _smError,
        onError: const Color(0xFF2A0E0E),
        errorContainer: const Color(0xFF5A1F1F),
        onErrorContainer: const Color(0xFFFFD9D9),
        inversePrimary: _swPrimary,
      );

  /// 经典蓝：版式同 sonar，配色参照 Telegram 浅色，不跟随系统明暗。
  static ThemeData classicBlueTheme() => _sonarVariantTheme(
        brightness: Brightness.light,
        bg: _cbBg,
        surface: _cbSurface,
        surfaceHigh: _cbSurfaceHigh,
        outline: _cbOutline,
        outlineVariant: _cbOutlineVariant,
        text: _cbText,
        muted: _cbMuted,
        primary: DesktopLayout.enabled ? _cbMacPrimary : _cbPrimary,
        onPrimary: const Color(0xFFFFFFFF),
        primaryContainer: const Color(0xFFE3F0FB),
        onPrimaryContainer: const Color(0xFF0B3A62),
        secondary: _cbSecondary,
        onSecondary: const Color(0xFFFFFFFF),
        secondaryContainer: const Color(0xFFE8EEF4),
        onSecondaryContainer: const Color(0xFF1C2A36),
        error: _cbError,
        onError: const Color(0xFFFFFFFF),
        errorContainer: const Color(0xFFFDE3E3),
        onErrorContainer: const Color(0xFF6E1414),
        inversePrimary: const Color(0xFF8CC4F2),
        bubbles: const ChatBubbleMeta(
          sentBgColor: _cbSentBubble,
          sentTextColor: _cbText,
          sentMetaColor: _cbSentMeta,
          receivedBgColor: Color(0xFFFFFFFF),
          receivedTextColor: _cbText,
          receivedMetaColor: _cbMuted,
          sentShadow: _cbBubbleShadow,
          receivedShadow: _cbBubbleShadow,
          chatBackgroundColor: _cbChatBg,
        ),
      );

  /// 经典蓝·夜间：同经典蓝版式，配色参照 Telegram iOS 夜间模式
  /// （纯黑底、深灰卡片、蓝色主色、发出气泡为蓝底白字）。
  static ThemeData classicNightTheme() => _sonarVariantTheme(
        brightness: Brightness.dark,
        bg: const Color(0xFF000000),
        surface: const Color(0xFF1C1C1D),
        surfaceHigh: const Color(0xFF2C2C2E),
        outline: const Color(0xFF38383A),
        outlineVariant: const Color(0xFF242426),
        text: const Color(0xFFFFFFFF),
        muted: const Color(0xFF8D8E93),
        primary: const Color(0xFF3E88F7),
        onPrimary: const Color(0xFFFFFFFF),
        primaryContainer: const Color(0xFF16304F),
        onPrimaryContainer: const Color(0xFFCFE3FF),
        secondary: const Color(0xFF5E9CF8),
        onSecondary: const Color(0xFFFFFFFF),
        secondaryContainer: const Color(0xFF1F2A38),
        onSecondaryContainer: const Color(0xFFD6E2F0),
        error: const Color(0xFFFF453A),
        onError: const Color(0xFFFFFFFF),
        errorContainer: const Color(0xFF5A1F1F),
        onErrorContainer: const Color(0xFFFFD9D9),
        inversePrimary: _cbPrimary,
        bubbles: const ChatBubbleMeta(
          sentBgColor: Color(0xFF3E88F7),
          sentTextColor: Color(0xFFFFFFFF),
          sentMetaColor: Color(0xCCFFFFFF),
          receivedBgColor: Color(0xFF262628),
          receivedTextColor: Color(0xFFFFFFFF),
          receivedMetaColor: Color(0xFF8D8E93),
          sentShadow: [],
          receivedShadow: [],
          chatBackgroundColor: Color(0xFF0E0E0F),
        ),
      );

  /// sonar 配色变体共用构造器：版式（SkinKind.sonar）固定，只替换色板。
  /// [bubbles] 不传时沿用声呐的半透明主色气泡。
  static ThemeData _sonarVariantTheme({
    required Brightness brightness,
    required Color bg,
    required Color surface,
    required Color surfaceHigh,
    required Color outline,
    required Color outlineVariant,
    required Color text,
    required Color muted,
    required Color primary,
    required Color onPrimary,
    required Color primaryContainer,
    required Color onPrimaryContainer,
    required Color secondary,
    required Color onSecondary,
    required Color secondaryContainer,
    required Color onSecondaryContainer,
    required Color error,
    required Color onError,
    required Color errorContainer,
    required Color onErrorContainer,
    required Color inversePrimary,
    ChatBubbleMeta? bubbles,
  }) {
    final colorScheme = ColorScheme(
      brightness: brightness,
      primary: primary,
      onPrimary: onPrimary,
      primaryContainer: primaryContainer,
      onPrimaryContainer: onPrimaryContainer,
      secondary: secondary,
      onSecondary: onSecondary,
      secondaryContainer: secondaryContainer,
      onSecondaryContainer: onSecondaryContainer,
      error: error,
      onError: onError,
      errorContainer: errorContainer,
      onErrorContainer: onErrorContainer,
      surface: surface,
      onSurface: text,
      surfaceContainerHighest: surfaceHigh,
      onSurfaceVariant: muted,
      outline: outline,
      outlineVariant: outlineVariant,
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: text,
      onInverseSurface: bg,
      inversePrimary: inversePrimary,
    );
    final isLight = brightness == Brightness.light;

    final theme = ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: bg,
      // 正文用系统默认字体：CJK/日文假名/emoji 全走系统兜底，避免自定义
      // 字体+显式 fallback 造成假名/emoji 缺字。机器信息仍用 IBM Plex Mono（见 sonarMono）。
      appBarTheme: AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: bg,
        foregroundColor: text,
        shadowColor: Colors.transparent,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: surface,
        indicatorColor: primary.withValues(alpha: isLight ? 0.12 : 0.16),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            color: selected ? primary : muted,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          return IconThemeData(
            color: states.contains(WidgetState.selected) ? primary : muted,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: isLight ? text : surfaceHigh,
        contentTextStyle: TextStyle(color: isLight ? bg : text),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surfaceHigh,
        hintStyle: TextStyle(color: muted),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: outline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: outline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: primary, width: 1.5),
        ),
      ),
      cardTheme: CardThemeData(
        color: isLight ? surface : surfaceHigh,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: outline),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: outline,
        thickness: 1,
      ),
      extensions: <ThemeExtension<dynamic>>[
        const SkinMeta(kind: SkinKind.sonar),
        bubbles ??
            ChatBubbleMeta(
              sentBgColor: primary.withValues(alpha: 0.10),
              sentBorderColor: primary.withValues(alpha: 0.26),
              sentTextColor: text,
              sentMetaColor: muted,
              receivedBgColor: surfaceHigh,
              receivedTextColor: text,
              receivedMetaColor: muted,
              receivedBorderColor: outline,
            ),
      ],
    );
    return DesktopLayout.enabled ? _macTheme(theme) : theme;
  }

  /// 电脑上的字号、行高和滚动条，尺寸见 [TgMac]。手机不经过这里。
  static ThemeData _macTheme(ThemeData theme) {
    final text = theme.textTheme;
    final cs = theme.colorScheme;
    TextStyle? size(TextStyle? style, double size, [double height = 1.4]) =>
        style?.copyWith(fontSize: size, height: height, letterSpacing: 0);
    return theme.copyWith(
      // 对话框标题、输入框、列表行、按钮、提示条的文字都取自这里。
      // 按钮字号不要写进 ButtonStyle，那样会整个换掉字体
      textTheme: text.copyWith(
        headlineSmall: size(text.headlineSmall, TgMac.dialogTitle, 1.3)
            ?.copyWith(fontWeight: FontWeight.w600),
        titleLarge: size(text.titleLarge, TgMac.dialogTitle, 1.3)
            ?.copyWith(fontWeight: FontWeight.w600),
        titleMedium: size(text.titleMedium, TgMac.titleSize),
        titleSmall: size(text.titleSmall, TgMac.text),
        bodyLarge: size(text.bodyLarge, TgMac.text),
        bodyMedium: size(text.bodyMedium, TgMac.text),
        bodySmall: size(text.bodySmall, TgMac.note),
        labelLarge: size(text.labelLarge, TgMac.text),
        labelMedium: size(text.labelMedium, TgMac.note),
      ),
      dialogTheme: theme.dialogTheme.copyWith(
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(TgMac.cardRadius)),
        // 不限宽的话长文案会把对话框撑满整个窗口
        constraints: const BoxConstraints(minWidth: 280, maxWidth: 420),
      ),
      snackBarTheme: theme.snackBarTheme.copyWith(
        contentTextStyle: theme.snackBarTheme.contentTextStyle
            ?.copyWith(fontSize: TgMac.text, height: 1.4),
      ),
      inputDecorationTheme: theme.inputDecorationTheme.copyWith(
        isDense: true,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      ),
      // 不设 dense：它会把行首头像压到 40 高
      listTileTheme: const ListTileThemeData(
        minTileHeight: TgMac.formRow,
        minVerticalPadding: 4,
      ),
      // 细、浅，平时不显示，滚动时才出来
      scrollbarTheme: ScrollbarThemeData(
        thickness: const WidgetStatePropertyAll(6),
        radius: const Radius.circular(3),
        crossAxisMargin: 2,
        mainAxisMargin: 2,
        thumbVisibility: const WidgetStatePropertyAll(false),
        trackVisibility: const WidgetStatePropertyAll(false),
        thumbColor:
            WidgetStatePropertyAll(cs.onSurface.withValues(alpha: 0.28)),
      ),
    );
  }

  static Widget background({required Widget child}) {
    // 六套皮肤均使用纯色 scaffoldBackgroundColor，无需额外叠加层。
    return child;
  }

  static BoxDecoration panelDecoration(BuildContext context) {
    final theme = Theme.of(context);
    final isLight = theme.brightness == Brightness.light;
    // 浅色用 surface 浮在背景上；暗色用更高一档的 surfaceContainerHighest 与背景拉开层次。
    return BoxDecoration(
      color: isLight
          ? theme.colorScheme.surface
          : theme.colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(
        color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
      ),
      boxShadow: [
        BoxShadow(
          color: Colors.black.withValues(alpha: isLight ? 0.06 : 0.22),
          blurRadius: 12,
          offset: const Offset(0, 4),
        ),
      ],
    );
  }
}

class ChatBubbleMeta extends ThemeExtension<ChatBubbleMeta> {
  final Color sentBgColor;
  final Color sentTextColor;
  final Color sentMetaColor;
  // 发出气泡描边（声呐皮肤半透明底+描边所需；其它皮肤留 null 即不描边）。
  final Color? sentBorderColor;
  final Color receivedBgColor;
  final Color receivedTextColor;
  final Color receivedMetaColor;
  final Color? receivedBorderColor;
  final List<BoxShadow>? sentShadow;
  final List<BoxShadow>? receivedShadow;
  // 聊天页底色；null 时沿用 scaffoldBackgroundColor。
  // 经典蓝的白色收到气泡需要和白底列表页区分开的聊天区底色。
  final Color? chatBackgroundColor;

  const ChatBubbleMeta({
    required this.sentBgColor,
    required this.sentTextColor,
    required this.sentMetaColor,
    this.sentBorderColor,
    required this.receivedBgColor,
    required this.receivedTextColor,
    required this.receivedMetaColor,
    this.receivedBorderColor,
    this.sentShadow,
    this.receivedShadow,
    this.chatBackgroundColor,
  });

  @override
  ChatBubbleMeta copyWith({
    Color? sentBgColor,
    Color? sentTextColor,
    Color? sentMetaColor,
    Color? sentBorderColor,
    Color? receivedBgColor,
    Color? receivedTextColor,
    Color? receivedMetaColor,
    Color? receivedBorderColor,
    List<BoxShadow>? sentShadow,
    List<BoxShadow>? receivedShadow,
    Color? chatBackgroundColor,
  }) {
    return ChatBubbleMeta(
      sentBgColor: sentBgColor ?? this.sentBgColor,
      sentTextColor: sentTextColor ?? this.sentTextColor,
      sentMetaColor: sentMetaColor ?? this.sentMetaColor,
      sentBorderColor: sentBorderColor ?? this.sentBorderColor,
      receivedBgColor: receivedBgColor ?? this.receivedBgColor,
      receivedTextColor: receivedTextColor ?? this.receivedTextColor,
      receivedMetaColor: receivedMetaColor ?? this.receivedMetaColor,
      receivedBorderColor: receivedBorderColor ?? this.receivedBorderColor,
      sentShadow: sentShadow ?? this.sentShadow,
      receivedShadow: receivedShadow ?? this.receivedShadow,
      chatBackgroundColor: chatBackgroundColor ?? this.chatBackgroundColor,
    );
  }

  @override
  ChatBubbleMeta lerp(covariant ThemeExtension<ChatBubbleMeta>? other, double t) {
    if (other is! ChatBubbleMeta) return this;
    return ChatBubbleMeta(
      sentBgColor: Color.lerp(sentBgColor, other.sentBgColor, t)!,
      sentTextColor: Color.lerp(sentTextColor, other.sentTextColor, t)!,
      sentMetaColor: Color.lerp(sentMetaColor, other.sentMetaColor, t)!,
      sentBorderColor: Color.lerp(sentBorderColor, other.sentBorderColor, t),
      receivedBgColor: Color.lerp(receivedBgColor, other.receivedBgColor, t)!,
      receivedTextColor: Color.lerp(receivedTextColor, other.receivedTextColor, t)!,
      receivedMetaColor: Color.lerp(receivedMetaColor, other.receivedMetaColor, t)!,
      receivedBorderColor: Color.lerp(receivedBorderColor, other.receivedBorderColor, t),
      sentShadow: BoxShadow.lerpList(sentShadow, other.sentShadow, t),
      receivedShadow: BoxShadow.lerpList(receivedShadow, other.receivedShadow, t),
      chatBackgroundColor:
          Color.lerp(chatBackgroundColor, other.chatBackgroundColor, t),
    );
  }
}
