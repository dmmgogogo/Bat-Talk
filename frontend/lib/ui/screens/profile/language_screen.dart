// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/settings/settings_list.dart';

/// 语言用它自己的文字写的名称，任何界面语言下都一样。
String languageNativeName(AppLanguage language) => switch (language) {
      AppLanguage.en => 'English',
      AppLanguage.zh => '简体中文',
      AppLanguage.ja => '日本語',
    };

/// 「设置 → 语言」，点选立即生效。
class LanguageScreen extends ConsumerWidget {
  const LanguageScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current = ref.watch(appLanguageProvider);
    final text = AppText(current);
    return SettingsPage(title: text.t('language'), children: [
      SettingsGroup(children: [
        for (final language in AppLanguage.values)
          SettingsChoiceRow(
            title: languageNativeName(language),
            subtitle: _translatedName(language, text),
            selected: language == current,
            onTap: () =>
                ref.read(appLanguageProvider.notifier).setLanguage(language),
          ),
      ]),
    ]);
  }
}

/// 当前界面语言里的译名。和它自己的名称一样时返回 null，不重复显示。
String? _translatedName(AppLanguage language, AppText text) {
  final name = text.t(switch (language) {
    AppLanguage.en => 'language_english',
    AppLanguage.zh => 'language_chinese',
    AppLanguage.ja => 'language_japanese',
  });
  return name == languageNativeName(language) ? null : name;
}
