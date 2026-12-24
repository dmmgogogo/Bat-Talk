// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/local_store.dart';
import 'package:bat_talk/services/update/android_apk_installer.dart';
import 'package:bat_talk/services/update/release_manifest.dart';
import 'package:bat_talk/ui/desktop/adaptive_sheet.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

void main() {
  test('测试环境默认是手机，只有 macOS 或覆盖后才是桌面', () {
    expect(DesktopCaps.isDesktop, isFalse);
    expect(DesktopCaps.calls, isTrue);
    expect(DesktopCaps.resetIdentity, isTrue);

    for (final p in TargetPlatform.values) {
      debugDefaultTargetPlatformOverride = p;
      expect(DesktopLayout.enabled, p == TargetPlatform.macOS, reason: p.name);
    }
    debugDefaultTargetPlatformOverride = null;

    DesktopLayout.debugOverride = true;
    addTearDown(() => DesktopLayout.debugOverride = null);
    expect(DesktopCaps.isDesktop, isTrue);
    expect(DesktopCaps.calls, isTrue);
    expect(DesktopCaps.remotePush, isFalse);
  });

  test('三种语言的文案键一一对应，没有空文案', () {
    final source = File('lib/ui/i18n/app_text.dart').readAsStringSync();
    Map<String, String> table(String name) {
      final start = source.indexOf('Map<String, String> $name = {');
      final body = source.substring(start, source.indexOf('\n  };', start));
      return {
        for (final m in RegExp(
                r'''^    '([a-z0-9_]+)':\s*(['"])(.*?)\2,?$''',
                multiLine: true)
            .allMatches(body))
          m.group(1)!: m.group(3)!,
      };
    }

    // 电脑上用的说法：原键必须存在；写着「这台手机」的键要么有，要么电脑上到不了
    for (final (name, phone) in [
      ('_zh', '这台手机|你手机上|两台手机'),
      ('_en', '[Tt]his phone|the two phones|[Bb]oth phones'),
    ]) {
      final all = table(name);
      final unreachable = RegExp(
          r'^(call_|sonar_sas_|migration_err_(?!no_local_key)|reset_identity_body$)');
      for (final e in all.entries) {
        if (e.key.endsWith('_desktop')) {
          expect(all, contains(e.key.replaceFirst(RegExp(r'_desktop$'), '')));
        } else if (unreachable.hasMatch(e.key) ||
            !e.value.contains(RegExp(phone))) {
          continue;
        }
        expect(all['${e.key}_desktop'.replaceFirst('_desktop_desktop', '_desktop')],
            allOf(isNotNull, isNot(contains(RegExp(phone)))),
            reason: '$name ${e.key}');
      }
    }

    bool isNew(String k) => RegExp(
            r'^(.*_desktop$|desktop_|local_store_|about_|update_(check|latest)|upgrade_(version|notes|downloading|cancel|download_|verify|open|use|keep|recheck))')
        .hasMatch(k);
    final zh = table('_zh')..removeWhere((k, _) => !isNew(k));
    expect(zh.length, greaterThanOrEqualTo(38));
    for (final name in ['_en', '_ja']) {
      final other = table(name)..removeWhere((k, _) => !isNew(k));
      expect(other.keys.toSet(), zh.keys.toSet(), reason: name);
      final holes = RegExp(r'\{\w+\}');
      for (final k in zh.keys) {
        expect(other[k], isNotEmpty);
        expect(holes.allMatches(other[k]!).map((m) => m[0]).toSet(),
            holes.allMatches(zh[k]!).map((m) => m[0]).toSet(),
            reason: '$name $k 的占位符');
      }
    }
  });

  test('空实现失败关闭：清单不通过、不安装；手机不能全部清除', () async {
    await expectLater(
        verifyReleaseManifest(
            manifestBytes: const [],
            signatureBytes: const [],
            platform: ReleasePlatform.android),
        throwsA(isA<ReleaseManifestException>()));
    const release = ReleaseInfo(
        platform: ReleasePlatform.android,
        version: '9.9.9+999',
        buildNumber: 999,
        file: 'BatTalk-9.9.9-999.apk');
    expect('${release.downloadUri}',
        'https://chat.example.com/dl/BatTalk-9.9.9-999.apk');
    expect(await const AndroidApkInstaller().downloadAndInstall(release),
        isNot(ApkInstallResult.installerOpened));
    await expectLater(LocalStore.wipeAll(), throwsStateError);
    await expectLater(LocalStore.wipeAccount('prod_u1_'), throwsStateError);
  });

  test('手机的 LocalStore 不加密，旧数据照常读出', () async {
    final dir = await Directory.systemTemp.createTemp('local_store');
    Hive.init(dir.path);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    final old = await Hive.openBox(AppConfig.userBox);
    await old.put('token', 'abc');
    await old.close();

    await LocalStore.init();
    expect(LocalStore.cipher, isNull);
    final box = await LocalStore.openBox(AppConfig.userBox);
    expect(box.get('token'), 'abc');
  });

  testWidgets('手机打开聊天：当前导航里推入一个 MaterialPageRoute，关闭后返回结果',
      (tester) async {
    late BuildContext page;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) {
        page = context;
        return const Text('列表');
      }),
    ));
    expect(DesktopNav.isWide(page), isFalse);
    expect(DesktopNav.showBackButton(page), isTrue);

    late Route<dynamic> route;
    final result = openChatRoute<int>(page,
        target: const DetailTarget.chat(7), builder: (context) {
      route = ModalRoute.of(context)!;
      return const Text('聊天');
    });
    await tester.pumpAndSettle();
    expect(find.text('聊天'), findsOneWidget);
    expect(route, isA<MaterialPageRoute<int>>());
    expect(DesktopNav.current.value, isNull);
    Navigator.of(page).pop(3);
    expect(await result, 3);

    // 根导航没有挂载时不打开也不抛异常
    expect(
        await openChatRoute<int>(null,
            target: const DetailTarget.group(7),
            builder: (_) => const SizedBox()),
        isNull);
  });

  test('会话目标按值比较，私聊和群聊同号不相等', () {
    // ignore: prefer_const_constructors
    expect(DetailTarget.chat(int.parse('7')), const DetailTarget.chat(7));
    expect(const DetailTarget.chat(7), isNot(const DetailTarget.group(7)));
  });

  testWidgets('手机的操作菜单就是底部弹层', (tester) async {
    late BuildContext page;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(builder: (context) {
        page = context;
        return const SizedBox();
      })),
    ));
    final result = showAdaptiveSheet<int>(
        context: page,
        anchor: const Offset(10, 10),
        builder: (context) => TextButton(
            onPressed: () => Navigator.pop(context, 5),
            child: const Text('菜单项')));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    await tester.tap(find.text('菜单项'));
    await tester.pumpAndSettle();
    expect(await result, 5);
  });
}
