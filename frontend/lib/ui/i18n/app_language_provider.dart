// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:ui' show Locale, PlatformDispatcher;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';
import '../../config/app_config.dart';

enum AppLanguage {
  en('en'),
  zh('zh'),
  ja('ja');

  final String code;
  const AppLanguage(this.code);
}

class AppLanguageNotifier extends StateNotifier<AppLanguage> {
  static const String _languageKey = 'app_language';

  AppLanguageNotifier() : super(_readInitialLanguage());

  /// 从 Hive 直接读取当前语言（供非 Widget 代码使用）
  static AppLanguage currentLanguage() => _readInitialLanguage();

  static AppLanguage _readInitialLanguage() {
    final box = Hive.box(AppConfig.settingsBox);
    final raw = box.get(_languageKey) as String?;
    for (final language in AppLanguage.values) {
      if (raw == language.code) return language;
    }
    return _system;
  }

  /// 没选过语言时跟随手机。只在启动后取一次：运行途中改了系统语言，界面和通知也不会各说各的。
  static final AppLanguage _system =
      languageForLocales(PlatformDispatcher.instance.locales);

  /// 手机的语言按优先顺序排着，取第一个有译文的，都没有用英文。
  static AppLanguage languageForLocales(List<Locale> locales) {
    for (final locale in locales) {
      for (final language in AppLanguage.values) {
        if (locale.languageCode == language.code) return language;
      }
    }
    return AppLanguage.en;
  }

  Future<void> setLanguage(AppLanguage language) async {
    // 选的和现在跟随手机得到的一样也要存下来，以后改了手机语言不再跟着变
    state = language;
    final box = Hive.box(AppConfig.settingsBox);
    await box.put(_languageKey, language.code);
  }
}

final appLanguageProvider =
    StateNotifierProvider<AppLanguageNotifier, AppLanguage>(
  (ref) => AppLanguageNotifier(),
);
