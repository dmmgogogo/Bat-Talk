// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Mac 的「设置 → 通用」：什么时候自动打开、每一项的实际效果、权限和登录项的各种状态、清理缓存。
import 'dart:async';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/attachment_cache.dart';
import 'package:bat_talk/services/chat_drafts.dart';
import 'package:bat_talk/services/desktop_bridge.dart';
import 'package:bat_talk/services/desktop_prefs.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/desktop/desktop_shell.dart';
import 'package:bat_talk/ui/screens/auth/set_password_screen.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/screens/profile/general_screen.dart';
import 'package:bat_talk/ui/screens/profile/language_screen.dart';
import 'package:bat_talk/ui/screens/profile/profile_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/settings/settings_list.dart';
import 'package:bat_talk/utils/debug_log_buffer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'desktop_layout_test.dart' show FakeMessages;
import 'list_edges_test.dart' as lists;

const _channel = MethodChannel('secure_chat/push');
const _wide = Size(1298, 779), _narrow = Size(600, 779);

void main() {
  final calls = <MethodCall>[];
  late Map<String, Object?> native;

  setUpAll(lists.prepareLists);
  setUp(() async {
    await lists.openListBoxes();
    DesktopLayout.debugOverride = true;
    calls.clear();
    native = {
      'permissions': {
        'notifications': 'granted',
        'microphone': 'granted',
        'camera': 'undetermined',
      },
      'loginItem': 'disabled',
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      final answer = native[call.method];
      if (answer is Exception) throw answer;
      return answer;
    });
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    await lists.closeListBoxes();
  });

  Future<void> show(WidgetTester tester, Widget home,
      {Size size = _wide}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ...lists.listOverrides(),
        messagesProvider.overrideWith((ref, key) => FakeMessages()),
      ],
      child: MaterialApp(theme: AppSkin.classicBlueTheme(), home: home),
    ));
    await lists.settleLists(tester);
  }

  Future<void> resize(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    await lists.settleLists(tester);
  }

  Future<void> close(WidgetTester tester) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await lists.settleLists(tester);
  }

  Future<void> tab(WidgetTester tester, String name) =>
      tap(tester, find.byTooltip(name));
  Finder row(String title) => find.descendant(
      of: find.byType(ProfileScreen), matching: find.text(title));
  bool selected(WidgetTester tester, String title) => tester
      .widget<SettingsRow>(
          find.ancestor(of: row(title), matching: find.byType(SettingsRow)))
      .selected;
  Finder toggle(String title) => find.widgetWithText(SettingsSwitchRow, title);
  bool isOn(WidgetTester tester, String title) =>
      tester.widget<SettingsSwitchRow>(toggle(title)).value;
  String? value(WidgetTester tester, String title) => tester
      .widget<SettingsRow>(find.widgetWithText(SettingsRow, title))
      .value;
  int count(String method) => calls.where((c) => c.method == method).length;
  Object? saved(DesktopPref pref) =>
      Hive.box(AppConfig.settingsBox).get(pref.key);

  group('打开方式', () {
    testWidgets('宽窗口：第一次显示通用，之后恢复上次看的子页', (tester) async {
      await show(tester, const HomeScreen());
      expect(find.byType(GeneralScreen, skipOffstage: false), findsNothing);
      await tab(tester, '设置');
      expect(tester.getTopLeft(find.byType(GeneralScreen)).dx, greaterThan(300));
      expect(selected(tester, '通用'), isTrue);
      // 聊天标签的右边不留着它，回来再打开
      await tab(tester, '聊天');
      expect(find.byType(GeneralScreen, skipOffstage: false), findsNothing);
      expect(find.byType(DesktopEmptyDetail), findsOneWidget);
      await tab(tester, '设置');
      expect(find.byType(GeneralScreen), findsOneWidget);

      await tap(tester, row('语言'));
      expect(find.byType(LanguageScreen), findsOneWidget);
      // 打开聊天换掉子页，关掉聊天后右边是空的
      await tab(tester, '聊天');
      await tap(tester, find.text('Alice').first);
      expect(find.byType(ChatScreen), findsOneWidget);
      DesktopNav.closeDetail();
      await lists.settleLists(tester);
      expect(find.byType(DesktopEmptyDetail), findsOneWidget);
      await tab(tester, '设置');
      expect(find.byType(LanguageScreen), findsOneWidget);
      expect(find.byType(GeneralScreen), findsNothing);
      expect(selected(tester, '语言'), isTrue);
      await close(tester);
    });

    testWidgets('窄窗口：不自动打开，点了才进；变宽后右边不空着', (tester) async {
      await show(tester, const HomeScreen(), size: _narrow);
      await tab(tester, '设置');
      expect(find.byType(GeneralScreen, skipOffstage: false), findsNothing);
      expect(DesktopNav.settingsPage.value, isNull);
      await tap(tester, row('通用'));
      expect(tester.getSize(find.byType(GeneralScreen)).width, 600);
      await tap(tester, find.byTooltip('Back'));
      expect(find.byType(GeneralScreen, skipOffstage: false), findsNothing);
      await resize(tester, _wide);
      expect(find.byType(GeneralScreen), findsOneWidget);
      await close(tester);
    });

    testWidgets('开着聊天时切到设置：右边换成设置，切到别的标签换回那个聊天，草稿还在', (tester) async {
      // 草稿按登录的账号存
      await tester.runAsync(() => SignalProtocolService()
          .initialize(userId: 1, deviceId: AppConfig.defaultDeviceId));
      addTearDown(ChatDrafts.clear);
      await show(tester, const HomeScreen());
      await tap(tester, find.text('Alice').first);
      final target = DesktopNav.current.value;
      final input = find.descendant(
          of: find.byType(ChatScreen), matching: find.byType(TextField));
      await tester.enterText(input, '没写完');
      for (final other in ['聊天', '联系人']) {
        await tab(tester, '设置');
        expect(find.byType(GeneralScreen), findsOneWidget);
        expect(selected(tester, '通用'), isTrue);
        expect(find.byType(ChatScreen, skipOffstage: false), findsNothing);
        expect(DesktopNav.current.value, isNull, reason: '期间来的消息照常通知');
        await tab(tester, other);
        expect(find.byType(ChatScreen), findsOneWidget, reason: other);
        expect(DesktopNav.current.value, target);
        expect(tester.widget<TextField>(input).controller!.text, '没写完');
        expect(find.byType(GeneralScreen, skipOffstage: false), findsNothing);
      }
      // 回到设置时点开了别的聊天，就不再换回原来的
      await tab(tester, '设置');
      unawaited(openChatRoute<void>(null,
          target: const DetailTarget.chat(999),
          builder: (_) => const Scaffold(body: Text('通知点开的'))));
      await lists.settleLists(tester);
      await tab(tester, '聊天');
      expect(find.text('通知点开的'), findsOneWidget);
      await close(tester);
    });

    testWidgets('改密码、子页里又开了一层时切走不打断，做完再切走才换回聊天', (tester) async {
      await show(tester, const HomeScreen());
      await tap(tester, find.text('Alice').first);
      await tab(tester, '设置');
      await tap(tester, row('修改密码'));
      await tab(tester, '聊天');
      expect(find.byType(SetPasswordScreen), findsOneWidget);
      await tab(tester, '设置');
      await tap(tester, row('语言'));
      unawaited(Navigator.of(tester.element(find.byType(LanguageScreen)))
          .push(MaterialPageRoute<void>(builder: (_) => const Text('第二层'))));
      await lists.settleLists(tester);
      await tab(tester, '聊天');
      expect(find.text('第二层'), findsOneWidget);
      await tab(tester, '设置');
      DesktopNav.detailKey.currentState!.pop();
      await lists.settleLists(tester);
      await tab(tester, '聊天');
      expect(find.byType(ChatScreen), findsOneWidget);
      await close(tester);
    });

    testWidgets('在设置里把窗口变窄再切走：不会突然整窗打开聊天', (tester) async {
      await show(tester, const HomeScreen());
      await tap(tester, find.text('Alice').first);
      await tab(tester, '设置');
      await resize(tester, _narrow);
      await tab(tester, '聊天');
      expect(find.byType(ChatScreen), findsNothing);
      expect(find.text('Alice'), findsWidgets);
      await close(tester);
    });

    testWidgets('自动打开不收起通话画面，用户点开的才收', (tester) async {
      var reveals = 0;
      void onReveal() => reveals++;
      DesktopCommands.revealDetail.addListener(onReveal);
      addTearDown(() => DesktopCommands.revealDetail.removeListener(onReveal));
      await show(tester, const HomeScreen());
      await tab(tester, '设置');
      expect(find.byType(GeneralScreen), findsOneWidget);
      expect(reveals, 0);
      await tap(tester, row('语言'));
      expect(reveals, 1);
      await tap(tester, row('语言'));
      expect(reveals, 2);
      await close(tester);
    });

    testWidgets('子页自己关掉后回到通用；改密码不自动恢复', (tester) async {
      await show(tester, const HomeScreen());
      await tab(tester, '设置');
      Future<void> switchBack(Type expected, String why) async {
        await tab(tester, '聊天');
        await tab(tester, '设置');
        expect(find.byType(expected), findsOneWidget, reason: why);
      }

      await tap(tester, row('语言'));
      await tap(tester, find.byTooltip('Back').hitTestable());
      expect(find.byType(LanguageScreen), findsNothing);
      await switchBack(GeneralScreen, '点了返回');

      // 改成功后页面自己 pop
      await tap(tester, row('语言'));
      final password = row('修改密码').evaluate().isEmpty ? '设置密码' : '修改密码';
      await tap(tester, row(password));
      Navigator.of(tester.element(find.byType(SetPasswordScreen))).pop();
      await lists.settleLists(tester);
      await switchBack(GeneralScreen, '改完密码');
      expect(find.byType(SetPasswordScreen), findsNothing);

      // 填到一半被聊天换掉，也不再弹出空表单
      await tap(tester, row(password));
      await tab(tester, '聊天');
      expect(find.byType(SetPasswordScreen), findsOneWidget, reason: '切标签不打断');
      await tap(tester, find.text('Alice').first);
      DesktopNav.closeDetail();
      await lists.settleLists(tester);
      await tab(tester, '设置');
      expect(find.byType(GeneralScreen), findsOneWidget);
      expect(find.byType(SetPasswordScreen), findsNothing);
      await close(tester);
    });

    testWidgets('停在设置标签时关掉右边的聊天，马上补上；换聊天和窄窗口不补', (tester) async {
      await show(tester, const HomeScreen());
      void open(int id) => unawaited(openChatRoute<void>(null,
          target: DetailTarget.chat(id),
          builder: (_) => Scaffold(body: Text('聊天页$id'))));
      open(1);
      await tab(tester, '设置');
      expect(find.byType(GeneralScreen), findsOneWidget);
      open(2);
      await lists.settleLists(tester);
      expect(find.text('聊天页2'), findsOneWidget);
      DesktopNav.closeDetail();
      await lists.settleLists(tester);
      expect(find.byType(GeneralScreen), findsOneWidget);
      expect(selected(tester, '通用'), isTrue);

      await resize(tester, _narrow);
      open(3);
      await lists.settleLists(tester);
      DesktopNav.closeDetail();
      await lists.settleLists(tester);
      expect(find.byType(GeneralScreen, skipOffstage: false), findsNothing);
      await close(tester);
    });

    testWidgets('手机没有「通用」', (tester) async {
      DesktopLayout.debugOverride = false;
      await show(tester, const ProfileScreen(), size: const Size(390, 1200));
      expect(row('外观'), findsOneWidget);
      expect(row('通用'), findsNothing);
      await close(tester);
    });
  });

  group('开关', () {
    test('读不到、值不认识时用默认值', () async {
      final box = Hive.box(AppConfig.settingsBox);
      List<bool> all() => [for (final p in DesktopPref.values) p.isOn];
      const defaults = [true, true, true, false];
      expect(all(), defaults);
      for (final pref in DesktopPref.values) {
        await box.put(pref.key, '坏的');
      }
      expect(all(), defaults);
      await box.close();
      expect(all(), defaults);
      final prefs = DesktopPrefsNotifier();
      await prefs.set(DesktopPref.sound, false); // 存不上
      expect(prefs.state[DesktopPref.sound], isTrue, reason: '显示实际生效的值');
    });

    testWidgets('点了就生效并保存', (tester) async {
      await show(tester, const GeneralScreen(), size: const Size(700, 1200));
      for (final (title, pref) in [
        ('新消息通知', DesktopPref.notifications),
        ('提示音', DesktopPref.sound),
        ('程序坞图标显示未读数', DesktopPref.dockBadge),
      ]) {
        expect(isOn(tester, title), isTrue);
        await tap(tester, toggle(title));
        expect(isOn(tester, title), isFalse);
        expect(saved(pref), isFalse);
        expect(pref.isOn, isFalse);
        await tap(tester, toggle(title));
        expect(pref.isOn, isTrue);
      }
      bool chosen(String title) => tester
          .widget<SettingsChoiceRow>(
              find.widgetWithText(SettingsChoiceRow, title))
          .selected;
      const byReturn = '按 Return 发送，Shift+Return 换行';
      const byCommand = '按 ⌘+Return 发送，Return 换行';
      expect((chosen(byReturn), chosen(byCommand)), (true, false));
      await tap(tester, find.text(byCommand));
      expect((chosen(byReturn), chosen(byCommand)), (false, true));
      expect(DesktopPref.commandReturn.isOn, isTrue);
      expect(find.text('关闭通知后，来电仍会提醒。'), findsOneWidget);
      await close(tester);
    });

    testWidgets('未读数：关掉马上清空，打开马上补回', (tester) async {
      await show(tester, const HomeScreen());
      Object? badge() =>
          calls.where((c) => c.method == 'setBadge').lastOrNull?.arguments;
      final unread = badge();
      expect(unread, isA<int>());
      expect(unread as int, greaterThan(0), reason: '列表里有未读');
      await tab(tester, '设置');
      await tap(tester, toggle('程序坞图标显示未读数'));
      expect(badge(), 0);
      await tap(tester, toggle('程序坞图标显示未读数'));
      expect(badge(), unread);
      await close(tester);
    });
  });

  group('系统状态', () {
    testWidgets('权限三种状态；回到前台重新读；只有未允许的能点开系统设置', (tester) async {
      await show(tester, const GeneralScreen(), size: const Size(700, 1200));
      expect(value(tester, '麦克风'), '已允许');
      expect(value(tester, '摄像头'), '还没询问');
      expect(find.text('系统未允许通知'), findsNothing);
      await tap(tester, find.text('摄像头'));
      await tap(tester, find.text('麦克风'));
      expect(count('openSystemSettings'), 0);

      native['permissions'] = {
        'notifications': 'denied',
        'microphone': 'denied',
        'camera': 'denied',
      };
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.resumed
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await lists.settleLists(tester);
      expect(value(tester, '麦克风'), '未允许');
      expect(value(tester, '摄像头'), '未允许');
      expect(find.text('系统未允许通知'), findsOneWidget);
      await tap(tester, find.text('打开系统设置'));
      await tap(tester, find.text('麦克风'));
      await tap(tester, find.text('摄像头'));
      expect([
        for (final c in calls)
          if (c.method == 'openSystemSettings') c.arguments
      ], [
        'notifications',
        'microphone',
        'camera'
      ]);
      // 打开这个页面不能弹授权框
      expect(calls.map((c) => c.method).toSet(),
          {'permissions', 'loginItem', 'openSystemSettings'});
      await close(tester);
    });

    testWidgets('通知还没询问：点了才申请；允许后这一行消失，拒绝后变成未允许', (tester) async {
      for (final (answer, denied) in [('granted', false), ('denied', true)]) {
        calls.clear();
        native['permissions'] = {'notifications': 'undetermined'};
        await show(tester, const GeneralScreen(), size: const Size(700, 1200));
        expect(find.text('允许通知'), findsOneWidget);
        expect(find.text('系统未允许通知'), findsNothing);
        expect(count('requestNotifications'), 0, reason: '打开页面不申请');
        native['permissions'] = {'notifications': answer};
        await tap(tester, find.text('允许通知'));
        expect(count('requestNotifications'), 1);
        expect(find.text('允许通知'), findsNothing);
        expect(find.text('系统未允许通知'), denied ? findsOneWidget : findsNothing);
        await close(tester);
      }
    });

    testWidgets('登录项等待批准时能取消登记，红字消失', (tester) async {
      native['loginItem'] = 'requiresApproval';
      await show(tester, const GeneralScreen(), size: const Size(700, 1200));
      expect(find.text('需要在系统设置里允许'), findsOneWidget);
      native['setLoginItem'] = 'disabled';
      await tap(tester, find.text('取消'));
      expect(calls.lastWhere((c) => c.method == 'setLoginItem').arguments, false);
      expect(find.text('需要在系统设置里允许'), findsNothing);
      expect(isOn(tester, '登录 Mac 时自动打开'), isFalse);
      await close(tester);
    });

    testWidgets('登录项：默认关，跟着系统的结果走；没改成时提示', (tester) async {
      const title = '登录 Mac 时自动打开';
      await show(tester, const GeneralScreen(), size: const Size(700, 1200));
      expect(isOn(tester, title), isFalse);
      native['setLoginItem'] = 'enabled';
      await tap(tester, toggle(title));
      expect(isOn(tester, title), isTrue);
      expect(calls.lastWhere((c) => c.method == 'setLoginItem').arguments, true);

      native['setLoginItem'] = PlatformException(code: 'LOGIN_ITEM_FAILED');
      native['loginItem'] = 'enabled';
      await tap(tester, toggle(title));
      expect(isOn(tester, title), isTrue);
      expect(find.text('没有改成，请重试'), findsOneWidget);

      native['setLoginItem'] = 'requiresApproval';
      await tap(tester, toggle(title));
      expect(isOn(tester, title), isFalse, reason: '批准之前不会自动打开');
      expect(find.text('需要在系统设置里允许'), findsOneWidget);
      await tap(tester, find.text('打开系统设置'));
      expect(count('openLoginItemSettings'), 1);
      await close(tester);
    });

    testWidgets('macOS 12 和原生端没有这些方法时不显示，也不报错', (tester) async {
      native = {};
      await show(tester, const GeneralScreen(), size: const Size(700, 1200));
      expect(find.text('启动'), findsNothing);
      expect(find.text('通话权限'), findsNothing);
      expect(toggle('新消息通知'), findsOneWidget);
      native = {
        for (final m in ['permissions', 'loginItem'])
          m: PlatformException(code: 'X')
      };
      expect(await DesktopBridge.permissions(), isEmpty);
      expect(await DesktopBridge.loginItem(), isNull);
      native = {
        'permissions': {'camera': '不认识', 'microphone': 3},
        'loginItem': '不认识'
      };
      expect(await DesktopBridge.permissions(), isEmpty);
      expect(await DesktopBridge.loginItem(), isNull);
      await close(tester);
    });
  });

  group('清理缓存', () {
    late Directory temp;
    const cached = ['encrypted_images/a.dec', 'dec_voice_b.m4a'];
    const kept = [
      'voice_123.m4a',
      'camera_photos/c.jpg',
      'outgoing_images/d.png',
      'attachments/outgoing_x/e.pdf',
      'other.txt',
    ];
    setUp(() {
      temp = Directory.systemTemp.createTempSync('general_cache');
      for (final name in [...cached, ...kept]) {
        File('${temp.path}/$name')
          ..createSync(recursive: true)
          ..writeAsBytesSync(List.filled(1024, 1));
      }
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => temp.path);
    });
    tearDown(() => temp.deleteSync(recursive: true));
    bool exists(String name) => File('${temp.path}/$name').existsSync();

    test('只算、只删能重新下载的图片和语音，正在发送的不动', () async {
      expect(await AttachmentCache.size(), 2048);
      expect(await AttachmentCache.clear(), isTrue);
      expect(cached.where(exists), isEmpty);
      expect(kept.where(exists), kept);
      expect(Directory('${temp.path}/encrypted_images').existsSync(), isTrue);
      expect(await AttachmentCache.size(), 0);
      expect(await AttachmentCache.clear(), isTrue);
    });

    test('失败的日志只有异常类型和错误码，没有路径', () async {
      final images = '${temp.path}/encrypted_images';
      Future<void> chmod(String mode) => Process.run('chmod', [mode, images]);
      addTearDown(() => chmod('755'));
      DebugLogBuffer.instance.clear();
      await chmod('555'); // 能列出，不能删
      expect(await AttachmentCache.clear(), isFalse);
      expect(exists(cached.last), isFalse, reason: '其余的照删');
      await chmod('000'); // 不能列出
      expect(await AttachmentCache.size(), isNull);
      expect(await AttachmentCache.clear(), isFalse);
      final log = [
        for (final entry in DebugLogBuffer.instance.entries) entry.message
      ];
      for (final what in ['删除失败', '统计失败', '清理失败']) {
        expect(log, contains(matches('$what: PathAccessException 13')));
      }
      expect(log.join(), isNot(contains('/')));
      expect(log.join(), isNot(contains('.dec')));
    });

    testWidgets('显示大小，确认后才清理', (tester) async {
      Future<void> settle() async {
        // 读写真实文件，每一步都要让真实时间走一下
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)));
          await tester.pump(const Duration(milliseconds: 20));
        }
      }

      await show(tester, const GeneralScreen(), size: const Size(700, 1200));
      await settle();
      expect(value(tester, '清理缓存'), '2 KB');
      await tap(tester, find.text('清理缓存'));
      await tap(tester, find.text('取消'));
      await settle();
      expect(exists(cached.first), isTrue);
      await tap(tester, find.text('清理缓存'));
      await tap(tester, find.text('清理'));
      await settle();
      expect(cached.where(exists), isEmpty);
      expect(value(tester, '清理缓存'), '0 KB');
      await close(tester);
    });
  });
}
