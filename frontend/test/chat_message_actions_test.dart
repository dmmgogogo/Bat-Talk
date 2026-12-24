// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 私聊长按菜单的「复制」和置顶栏预览：只有文字消息能复制、能原样显示。
//
// 图片 / 文件 / 语音的明文是 JSON，带着附件的解密密钥 file_key / file_iv，
// 拿到链接再加这两个值就能解开附件；以前长按这些消息也有「复制」，
// 置顶后置顶栏也直接显示这段 JSON。
import 'package:flutter_test/flutter_test.dart';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';

void main() {
  const zh = AppText(AppLanguage.zh);

  test('非文字消息都有占位文案（不复制、置顶栏不露出 JSON）', () {
    const expected = {
      AppConfig.messageTypeImage: '[图片]',
      AppConfig.messageTypeVideo: '[视频]',
      AppConfig.messageTypeFile: '[文件]',
      AppConfig.messageTypeAudio: '[语音]',
      AppConfig.messageTypeCall: '[通话]',
      AppConfig.messageTypeSticker: '[贴纸]',
    };
    expected.forEach((type, label) {
      final key = nonTextPreviewKey(type);
      expect(key, isNotNull, reason: 'type $type');
      expect(zh.t(key!), label, reason: 'type $type');
    });
  });

  test('文字消息没有占位：照常显示原文、可以复制', () {
    expect(nonTextPreviewKey(AppConfig.messageTypeText), isNull);
  });
}
