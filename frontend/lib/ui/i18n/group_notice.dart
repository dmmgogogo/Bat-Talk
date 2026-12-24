// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';

import 'app_language_provider.dart';
import 'app_text.dart';

/// 群系统通知的显示文字：支持 JSON 结构化格式（后端持久化）和纯文本（旧数据）。
String formatGroupNotice(String raw, AppLanguage language) {
  if (!raw.startsWith('{')) return raw;
  final text = AppText(language);
  try {
    final Map<String, dynamic> data = jsonDecode(raw);
    final action = data['action']?.toString() ?? '';
    switch (action) {
      case 'joined':
        final name = data['name']?.toString() ?? '?';
        return text.t('group_notice_joined').replaceAll('{name}', name);
      case 'invited':
        final names = data['names'];
        final separator = language == AppLanguage.zh ? '、' : ', ';
        final nameStr = names is List
            ? names.map((e) => e.toString()).join(separator)
            : names?.toString() ?? '?';
        final inviter = data['inviter']?.toString() ?? '?';
        return text
            .t('group_notice_invited')
            .replaceAll('{name}', nameStr)
            .replaceAll('{inviter}', inviter);
      case 'left':
        final name = data['name']?.toString() ?? '?';
        return text.t('group_notice_left').replaceAll('{name}', name);
      case 'kicked':
        final name = data['name']?.toString() ?? '?';
        final op = data['operator']?.toString() ?? text.t('group_admin');
        return text
            .t('group_notice_kicked')
            .replaceAll('{name}', name)
            .replaceAll('{operator}', op);
      default:
        return raw;
    }
  } catch (_) {
    return raw;
  }
}
