// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';
import '../../config/app_config.dart';

enum AppThemeSkin {
  modernBusiness,
  cream,
  graphitePurple,
  sonar,
  sonarWarm,
  sonarMidnight,
  classicBlue,
  classicNight,
}

/// 设置里可选的皮肤：参照 Telegram 只保留一套经典蓝，外加它的夜间版；第一个为默认。
/// 奶油、石墨宝紫、三套声呐配色和极简商务 2026-10 起隐藏（主题代码保留，只是不再提供入口，
/// 选过它们的老用户启动时回落到经典蓝）。
const List<AppThemeSkin> selectableSkins = [
  AppThemeSkin.classicBlue,
  AppThemeSkin.classicNight,
];

class ThemeSkinNotifier extends StateNotifier<AppThemeSkin> {
  static const String _skinKey = 'theme_skin';

  ThemeSkinNotifier() : super(_readInitialSkin());

  static AppThemeSkin _readInitialSkin() {
    final box = Hive.box(AppConfig.settingsBox);
    final raw = box.get(_skinKey) as String?;
    // 仅识别当前可选的皮肤；老版本已删除的皮肤（classic / darkTech / stellarGray）
    // 和已隐藏的皮肤在持久化中残留时一律降级到默认——
    // 前者避免读到无效枚举后崩溃，后者避免用户停在一个菜单里选不回来的皮肤上。
    for (final skin in selectableSkins) {
      if (raw == skin.name) return skin;
    }
    // 首次启动 / 降级：默认经典蓝（浅色，参照 Telegram 配色）
    return selectableSkins.first;
  }

  Future<void> setSkin(AppThemeSkin skin) async {
    if (state == skin) return;
    state = skin;
    final box = Hive.box(AppConfig.settingsBox);
    await box.put(_skinKey, skin.name);
  }
}

final appThemeSkinProvider =
    StateNotifierProvider<ThemeSkinNotifier, AppThemeSkin>(
  (ref) => ThemeSkinNotifier(),
);
