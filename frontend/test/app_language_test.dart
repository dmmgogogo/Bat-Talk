// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';
import 'dart:ui';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

void main() {
  test('没选过语言时跟随手机：取第一个有译文的，都没有用英文', () {
    for (final (locales, want) in const [
      ([Locale('zh', 'CN')], AppLanguage.zh),
      (
        [Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant')],
        AppLanguage.zh
      ),
      ([Locale('ja', 'JP'), Locale('zh')], AppLanguage.ja),
      ([Locale('fr'), Locale('zh'), Locale('en')], AppLanguage.zh),
      ([Locale('en', 'SG'), Locale('zh')], AppLanguage.en),
      ([Locale('fr')], AppLanguage.en),
      (<Locale>[], AppLanguage.en),
    ]) {
      expect(AppLanguageNotifier.languageForLocales(locales), want,
          reason: '$locales');
    }
  });

  test('选过的以选的为准；选的和手机一样也记下来', () async {
    final dir = await Directory.systemTemp.createTemp('language');
    Hive.init(dir.path);
    final box = await Hive.openBox(AppConfig.settingsBox);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    final notifier = AppLanguageNotifier();
    addTearDown(notifier.dispose);
    final system = notifier.state;
    await notifier.setLanguage(system);
    expect(box.get('app_language'), system.code);
    for (final language in AppLanguage.values) {
      await notifier.setLanguage(language);
      expect(AppLanguageNotifier.currentLanguage(), language);
    }
  });

  test('三种语言的键完全一致', () {
    final keys = AppText.tables[AppLanguage.zh]!.keys.toSet();
    expect(AppText.tables.keys, containsAll(AppLanguage.values));
    for (final MapEntry(key: language, value: table)
        in AppText.tables.entries) {
      expect(keys.difference(table.keys.toSet()), isEmpty, reason: '$language 缺');
      expect(table.keys.toSet().difference(keys), isEmpty, reason: '$language 多');
    }
  });
}
