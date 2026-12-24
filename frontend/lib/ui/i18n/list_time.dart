// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:intl/intl.dart';

import 'app_language_provider.dart';
import 'app_text.dart';

/// 会话列表、群列表右上角的时间。
String formatListTime(DateTime date, AppLanguage language) {
  final diff = DateTime.now().difference(date);
  final locale = switch (language) {
    AppLanguage.zh => 'zh_CN',
    AppLanguage.ja => 'ja_JP',
    AppLanguage.en => 'en_US',
  };

  if (diff.inDays == 0) {
    return DateFormat('HH:mm').format(date);
  } else if (diff.inDays == 1) {
    return AppText(language).t('yesterday');
  } else if (diff.inDays < 7) {
    return DateFormat('EEE', locale).format(date);
  } else {
    return DateFormat('MM-dd').format(date);
  }
}
