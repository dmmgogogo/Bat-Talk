// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/sticker.dart';
import 'package:bat_talk/services/message_service.dart';

void main() {
  group('StickerCodec', () {
    test('目录里每张贴纸编码后都能原样解出来', () {
      for (final pack in StickerCatalog.packs) {
        for (final sticker in pack.stickers) {
          expect(StickerCodec.decode(StickerCodec.encode(sticker)), sticker);
        }
      }
    });

    test('明文是一句看得懂的话（旧版本会原样显示它），不是 JSON', () {
      expect(StickerCodec.encode(const StickerRef('bat', 'hi')), '[贴纸] bat/hi');
    });

    test('解析不了的载荷一律返回 null，由界面显示「[贴纸]」占位', () {
      const bad = [
        '',
        'hello',
        '[贴纸]',
        '[贴纸] bat',
        '[贴纸] bat/',
        '[贴纸] /hi',
        '[贴纸]bat/hi',
        ' [贴纸] bat/hi',
        '[贴纸] bat/hi ',
        '[贴纸] bat/hi\n',
        '[贴纸] BAT/HI',
        '[贴纸] bat/hi/extra',
        '[贴纸] ../bat/hi',
        '[Sticker] bat/hi',
        '{"pack":"bat","id":"hi"}',
      ];
      for (final s in bad) {
        expect(StickerCodec.decode(s), isNull, reason: s);
      }
      expect(StickerCodec.decode(null), isNull);
    });

    test('格式对但本机没有的组 / 贴纸（比如新版本才有的）返回 null', () {
      expect(StickerCodec.decode('[贴纸] newpack/hi'), isNull);
      expect(StickerCodec.decode('[贴纸] bat/not_exist'), isNull);
      expect(StickerCodec.decode('[贴纸] emoji/hi'), isNull);
    });
  });

  group('StickerRef.fromKey', () {
    test('只认目录里有的贴纸', () {
      expect(StickerRef.fromKey('emoji/joy'), const StickerRef('emoji', 'joy'));
      expect(StickerRef.fromKey('emoji/nope'), isNull);
      expect(StickerRef.fromKey('emoji'), isNull);
      expect(StickerRef.fromKey('a/b/c'), isNull);
    });
  });

  test('目录和资源文件一一对应', () {
    for (final pack in StickerCatalog.packs) {
      final dir = Directory('assets/stickers/${pack.id}');
      final files = dir
          .listSync()
          .whereType<File>()
          .map((f) => f.uri.pathSegments.last)
          .where((name) => name.endsWith('.webp'))
          .map((name) => name.substring(0, name.length - '.webp'.length))
          .toSet();
      expect(files, pack.stickerIds.toSet(), reason: pack.id);
      expect(pack.stickerIds.toSet().length, pack.stickerIds.length,
          reason: '${pack.id} 里有重复的贴纸 id');
    }
  });

  group('pushRecentSticker', () {
    test('新的放最前、去重', () {
      expect(pushRecentSticker(['bat/hi', 'bat/ok'], 'bat/ok'),
          ['bat/ok', 'bat/hi']);
      expect(pushRecentSticker([], 'bat/hi'), ['bat/hi']);
    });

    test('最多保留 max 个', () {
      final recent = [for (var i = 0; i < 20; i++) 'k$i'];
      final next = pushRecentSticker(recent, 'new');
      expect(next.length, 20);
      expect(next.first, 'new');
      expect(next, isNot(contains('k19')));
    });
  });

  test('会话列表预览：占位文字跟随语言，不露出明文', () async {
    final dir = await Directory.systemTemp.createTemp('preview');
    Hive.init(dir.path);
    final box = await Hive.openBox(AppConfig.settingsBox);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    String preview(int type) =>
        MessageService.messagePreview('[贴纸] bat/hi', type);
    for (final (language, sticker, call) in [
      ('zh', '[贴纸]', '[通话]'),
      ('en', '[Sticker]', '[Call]'),
    ]) {
      await box.put('app_language', language);
      expect(preview(AppConfig.messageTypeSticker), sticker);
      expect(preview(AppConfig.messageTypeCall), call);
    }
    expect(MessageService.messagePreview('你好', AppConfig.messageTypeText), '你好');
  });
}
