// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 图片缓存：地址不可信时，缓存里有也不显示（规格 1.4）。
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/ui/screens/chat/widgets/encrypted_image.dart';
import 'package:bat_talk/utils/attachment_payload.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('先查地址再读缓存', (tester) async {
    final temp = Directory.systemTemp.createTempSync('encrypted_image');
    addTearDown(() => temp.deleteSync(recursive: true));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => temp.path);
    final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAD'
        'UlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
    final dir = Directory('${temp.path}/encrypted_images')..createSync();

    Future<int> imagesFor(String url) async {
      final key = attachmentCacheKey(AppConfig.resolveFileUrl(url), 'k', 'i');
      File('${dir.path}/$key.dec').writeAsBytesSync(png);
      await tester.pumpWidget(MaterialApp(
          home: EncryptedImage(
              key: ValueKey(url), imageUrl: url, fileKey: 'k', fileIv: 'i')));
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      return find.byType(Image).evaluate().length;
    }

    expect(await imagesFor('/uploads/messages/a.jpg'), 1);
    expect(await imagesFor('https://evil.example/uploads/messages/a.jpg'), 0);
    expect(await imagesFor('http://[192.168./uploads/messages/a.jpg'), 0);
  });
}
