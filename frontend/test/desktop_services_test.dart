// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 桌面的服务层开关：附件存到「下载/Bat Talk」、不登记推送、不能内购。
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/attachment_service.dart';
import 'package:bat_talk/services/local_content_cleaner.dart';
import 'package:bat_talk/services/push_token_service.dart';
import 'package:bat_talk/services/support_service.dart';
import 'package:bat_talk/utils/attachment_payload.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory downloads;
  late List<String> opened;
  late List<String> shared;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('bat_talk_svc')).path);
    await Hive.openBox(AppConfig.settingsBox);
  });

  setUp(() async {
    DesktopLayout.debugOverride = true;
    downloads = await Directory.systemTemp.createTemp('bat_talk_downloads');
    opened = [];
    shared = [];
    final open = AttachmentService.openFile;
    final share = AttachmentService.shareFile;
    final dir = AttachmentService.downloadsDirectory;
    AttachmentService.fetch = (_) async => Uint8List.fromList([1, 2, 3]);
    AttachmentService.downloadsDirectory = () async => downloads;
    AttachmentService.openFile = (p) async {
      opened.add(p);
      return true;
    };
    AttachmentService.shareFile = (p) async => shared.add(p);
    addTearDown(() async {
      DesktopLayout.debugOverride = null;
      AttachmentService.fetch = AttachmentService.fetchWithoutRedirect;
      AttachmentService.openFile = open;
      AttachmentService.shareFile = share;
      AttachmentService.downloadsDirectory = dir;
      await downloads.delete(recursive: true);
    });
  });

  Future<bool> openNamed(String? name) => const AttachmentService()
      .openAttachment(AttachmentPayload.parse(
          jsonEncode({'url': '/uploads/messages/a', 'name': name}))!);

  List<String> saved() => [
        for (final e in downloads.listSync(recursive: true))
          if (e is File) e.path.substring(downloads.path.length + 1)
      ]..sort();

  test('附件存到「下载/Bat Talk」并打开，重名加序号、不覆盖', () async {
    final mine = File('${downloads.path}/Bat Talk/报告.pdf');
    await mine.create(recursive: true);
    await mine.writeAsString('原有');

    expect(await openNamed('报告.pdf'), isTrue);
    expect(await openNamed('报告.pdf'), isTrue);
    expect(saved(), [
      'Bat Talk/报告 (1).pdf',
      'Bat Talk/报告 (2).pdf',
      'Bat Talk/报告.pdf',
    ]);
    expect(await mine.readAsString(), '原有');
    expect(await File(opened.first).readAsBytes(), [1, 2, 3]);
    expect(opened, [
      '${downloads.path}/Bat Talk/报告 (1).pdf',
      '${downloads.path}/Bat Talk/报告 (2).pdf',
    ]);
    expect(shared, isEmpty);
  });

  test('文件名先清洗：不能写到目录外，可执行的后缀补 .bin', () async {
    await openNamed('../../evil.app');
    await openNamed('..');
    await openNamed('run.command');
    expect(saved(), [
      'Bat Talk/evil.app.bin',
      'Bat Talk/file.bin',
      'Bat Talk/run.command.bin',
    ]);
  });

  test('html、xml 只保存，不打开也不分享', () async {
    expect(await openNamed('a.HTML'), isFalse);
    expect(await openNamed('b.xml'), isFalse);
    expect(saved(), ['Bat Talk/a.HTML', 'Bat Talk/b.xml']);
    expect(opened, isEmpty);
    expect(shared, isEmpty);
  });

  test('没有应用能打开时文件仍保留，返回 false', () async {
    AttachmentService.openFile = (_) async => throw PlatformException(code: 'x');
    expect(await openNamed('a.pdf'), isFalse);
    expect(saved(), ['Bat Talk/a.pdf']);
    expect(shared, isEmpty);
  });

  test('下载途中退出登录：不落盘、不打开', () async {
    AttachmentService.fetch = (_) async {
      await LocalContentCleaner.wipe('dev_u1_');
      return Uint8List(1);
    };
    expect(await openNamed('a.pdf'), isFalse);
    expect(saved(), isEmpty);
    expect(opened, isEmpty);
  });

  test('桌面不请求推送授权、不取推送 token、不转发刷新', () async {
    final calls = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('secure_chat/push');
    messenger.setMockMethodCallHandler(channel, (c) async {
      calls.add(c.method);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final refreshed = <PushRegistration>[];
    final sub =
        PushTokenService().tokenRefreshStream.listen(refreshed.add);
    addTearDown(sub.cancel);

    expect(await PushTokenService().getRegistration(), isNull);
    PushTokenService().handleNativeTokenRefresh('t');
    await pumpEventQueue();
    expect(calls, isEmpty);
    expect(refreshed, isEmpty);

    DesktopLayout.debugOverride = false;
    expect(await PushTokenService().getRegistration(), isNotNull);
    expect(calls, contains('getPushToken'));
  });

  test('桌面内购直接拒绝，不连接商店', () async {
    await expectLater(
        SupportService().purchaseIOSSupport(amount: 1),
        throwsA(isA<SupportPurchaseException>()
            .having((e) => e.stage, 'stage', 'availability')
            .having((e) => e.message, 'message', contains('not supported'))));
  });
}
