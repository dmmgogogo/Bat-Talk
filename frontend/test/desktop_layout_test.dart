// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 电脑界面的尺寸，照 Mac 版 Telegram 在 1298×779 窗口里的实测坐标，误差不超过 2 点；
// 窄窗口、选中行、背景。MAC_SHOTS=<目录> MAC_FONTS=<目录> 时出图。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/desktop/desktop_row.dart';
import 'package:bat_talk/ui/desktop/desktop_shell.dart';
import 'package:bat_talk/ui/desktop/desktop_tab_bar.dart';
import 'package:bat_talk/ui/desktop/window_hit.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/chat/contact_info_screen.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_bubble.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_composer.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_security.dart';
import 'package:bat_talk/ui/screens/friends/new_chat_screen.dart';
import 'package:bat_talk/ui/screens/friends/new_contact_screen.dart';
import 'package:bat_talk/ui/screens/home/chat_list_row.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/tg_mac_metrics.dart';
import 'package:bat_talk/ui/theme/tg_chat_metrics.dart';
import 'package:bat_talk/ui/widgets/chat_wallpaper.dart';
import 'package:bat_talk/ui/widgets/settings/settings_list.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';
import 'package:bat_talk/ui/widgets/sonar/sonar_search_field.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'list_edges_test.dart' as lists;

final _shot = GlobalKey();

class FakeMessages extends MessagesNotifier {
  FakeMessages() : super(MessageService(), 1, 100) {
    super.state = AsyncValue.data(_list);
  }

  static const _recent = [
    (true, '好，我带水和吃的'),
    (false, '记得穿防滑的鞋'),
    (false, '早上八点，地铁口见'),
    (true, '可以啊，几点出发'),
    (false, '周末去爬山吗？'),
  ];

  /// 上面再加多少条旧消息，用来滚动。
  static int extra = 0;

  static List<Message> get _list => [
    for (final (i, (mine, text)) in [
      ..._recent,
      for (var i = 0; i < extra; i++) (i.isEven, '旧消息 $i'),
    ].indexed)
      Message(
          id: 1000 - i,
          messageKey: 'm$i',
          senderUserId: mine ? 1 : 100,
          senderDeviceId: 'd',
          encryptedContent: 'x',
          messageType: 1,
          isPreKeyMessage: false,
          sentAt: lists.now.millisecondsSinceEpoch ~/ 1000 - 600 - i * 60,
          decryptedContent: text),
  ];

  @override
  set state(AsyncValue<List<Message>> value) =>
      super.state = AsyncValue.data(_list);
}

/// 模拟窗口那边发来的询问。
Future<Object?> window(WidgetTester tester, String method,
    [Object? arguments]) async {
  Object? answer;
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'bat_talk/window',
      const StandardMethodCodec()
          .encodeMethodCall(MethodCall(method, arguments)),
      (data) => answer = const StandardMethodCodec().decodeEnvelope(data!));
  return answer;
}

void main() {
  setUpAll(lists.prepareLists);
  setUp(() async {
    await lists.openListBoxes();
    DesktopLayout.debugOverride = true;
    answerWindowHits();
  });
  tearDown(lists.closeListBoxes);

  Future<void> resize(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    await lists.settleLists(tester);
  }

  Future<void> show(WidgetTester tester,
      {ThemeData? theme, Size size = const Size(1298, 779)}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      overrides: [
        ...lists.listOverrides(),
        messagesProvider.overrideWith((ref, key) => FakeMessages()),
      ],
      child: RepaintBoundary(
        key: _shot,
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: theme ?? AppSkin.classicBlueTheme(),
            home: const HomeScreen()),
      ),
    ));
    await lists.settleLists(tester);
  }

  Future<void> close(WidgetTester tester) async {
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  }

  Finder row(String name) => find.ancestor(
      of: find.descendant(
          of: find.byKey(DesktopNav.masterKey), matching: find.text(name)),
      matching: find.byType(ChatListRow));
  Future<void> openAlice(WidgetTester tester) async {
    await tester.tap(row('Alice'));
    await lists.settleLists(tester);
  }

  Future<void> tab(WidgetTester tester, String name) async {
    await tester.tap(find.byTooltip(name));
    await lists.settleLists(tester);
  }

  void near(Rect actual, double left, double top, [double? width, double? height]) {
    expect(actual.left, closeTo(left, 2), reason: '左 $actual');
    expect(actual.top, closeTo(top, 2), reason: '上 $actual');
    if (width != null) expect(actual.width, closeTo(width, 2), reason: '宽 $actual');
    if (height != null) {
      expect(actual.height, closeTo(height, 2), reason: '高 $actual');
    }
  }

  testWidgets('1298×779：中栏、标签条、聊天页的位置', (tester) async {
    await show(tester);
    await openAlice(tester);
    Rect of(Finder f) => tester.getRect(f);
    near(of(find.byKey(DesktopNav.masterKey)), 8, 8, 316, 763);
    near(of(find.byTooltip('新建对话')), 280, 42, 30, 30);
    near(of(find.byType(SonarSearchField)), 18, 82, 296, 30);
    expect(find.text('搜索 (⌘K)'), findsOneWidget);
    final first = find.byType(ChatListRow).first;
    near(of(first), 8, 157, 316, 70);
    near(of(find.descendant(of: first, matching: find.byType(SkinAvatar))), 18,
        167, 50, 50);
    expect(
        of(find.descendant(of: row('Alice'), matching: find.text('Alice'))).left,
        closeTo(78, 1));
    near(
        of(find.descendant(
            of: find.byType(DesktopTabBar), matching: find.byType(ClipRRect))),
        28, 707, 276, 48);

    // 聊天页
    final header = find.byType(ChatDesktopHeader);
    final pills = find.descendant(of: header, matching: find.byType(GlassSurface));
    near(of(pills.first), 336, 12, null, 40);
    expect(of(pills.last).right, closeTo(1286, 2));
    expect(find.byType(ChatHeaderAction), findsNWidgets(3));
    expect(tester.getSize(find.byType(ChatHeaderAction).first),
        const Size(40, 40));
    near(of(find.widgetWithIcon(ComposerCircleButton, Icons.attach_file_rounded)),
        336, 727, 40, 40);
    near(of(find.widgetWithIcon(ComposerCircleButton, Icons.mic_none_rounded)),
        1246, 727, 40, 40);
    final last = find
        .ancestor(of: find.text('周末去爬山吗？'), matching: find.byType(ChatTextBubble));
    expect(of(last).height, closeTo(32, 1));
    expect(of(last).left, closeTo(343, 2));
    await close(tester);
  });

  testWidgets('设置：中栏列菜单，右侧内容最宽 600 居中，再开会话换回聊天背景', (tester) async {
    await show(tester);
    final wallpaper = find.byWidgetPredicate((w) =>
        w is CustomPaint && w.painter is ChatWallpaperPainter);
    expect(wallpaper, findsOneWidget, reason: '未选聊天时也是同一份背景');
    await tab(tester, '设置');
    await tester.tap(find.widgetWithText(SettingsRow, '语言'));
    await lists.settleLists(tester);
    expect(wallpaper, findsNothing, reason: '灰底');
    final selected = tester
        .widgetList<SettingsRow>(find.byType(SettingsRow))
        .where((r) => r.selected);
    expect(selected.single.title, '语言');
    near(tester.getRect(find.byWidget(selected.single)), 20,
        tester.getRect(find.byWidget(selected.single)).top, 292, 41);
    near(tester.getRect(find.byType(SettingsBackButton)), 336, 12, 40, 40);
    final card = tester.getRect(find
        .ancestor(
            of: find.byType(SettingsChoiceRow), matching: find.byType(SettingsGroup))
        .first);
    expect(card.width, lessThanOrEqualTo(600));
    expect(card.center.dx, closeTo(811, 1));
    await resize(tester, const Size(2200, 1200));
    expect(
        tester
            .getRect(find
                .ancestor(
                    of: find.byType(SettingsChoiceRow),
                    matching: find.byType(SettingsGroup))
                .first)
            .width,
        600);
    await tab(tester, '聊天');
    await openAlice(tester);
    expect(wallpaper, findsOneWidget);
    await close(tester);
  });

  testWidgets('点顶栏进资料页：整块打开、头像 120、按钮 56，返回回到聊天', (tester) async {
    await show(tester);
    await openAlice(tester);
    await tester.tap(find.descendant(
        of: find.byType(ChatDesktopHeader), matching: find.text('Alice')));
    await lists.settleLists(tester);
    final info = find.byType(ContactInfoScreen);
    near(tester.getRect(info), 324, 0, 974, 779);
    near(
        tester.getRect(
            find.descendant(of: info, matching: find.byType(SkinAvatar)).first),
        751, 22, 120, 120);
    final icon = tester.getCenter(
        find.descendant(of: info, matching: find.byIcon(Icons.call)));
    expect(icon.dy, closeTo(251, 2));
    expect(find.text('安全码'), findsOneWidget);
    await tester.tap(find.byType(SettingsBackButton));
    await lists.settleLists(tester);
    expect(info, findsNothing);
    expect(find.byType(ChatScreen), findsOneWidget);
    await close(tester);
  });

  testWidgets('进资料页：转场放完才换成灰底，返回时马上露出背景', (tester) async {
    await show(tester);
    await openAlice(tester);
    final wallpaper = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is ChatWallpaperPainter);
    await tester.tap(find.descendant(
        of: find.byType(ChatDesktopHeader), matching: find.text('Alice')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byType(ContactInfoScreen), findsOneWidget);
    expect(wallpaper, findsOneWidget, reason: '转场途中');
    await lists.settleLists(tester);
    expect(wallpaper, findsNothing);
    await tester.tap(find.byType(SettingsBackButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(wallpaper, findsOneWidget);
    await lists.settleLists(tester);
    await close(tester);
  });

  testWidgets('大窗口：顶栏和输入栏贴着右栏两边，不收成中间一列', (tester) async {
    await show(tester, size: const Size(2200, 1200));
    await openAlice(tester);
    expect(
        tester
            .getRect(find.widgetWithIcon(
                ComposerCircleButton, Icons.attach_file_rounded))
            .left,
        closeTo(336, 1));
    expect(
        tester
            .getRect(find.widgetWithIcon(
                ComposerCircleButton, Icons.mic_none_rounded))
            .right,
        closeTo(2188, 1));
    await close(tester);
  });

  testWidgets('窄窗口：内容让开红绿灯；安全状态一直完整', (tester) async {
    await show(tester);
    await openAlice(tester);
    void status() {
      final icon = find.descendant(
          of: find.byType(ChatDesktopHeader),
          matching: find.byType(ChatSecurityIcon));
      expect(tester.widget<ChatSecurityIcon>(icon).label, '端到端加密，未验证');
      expect(tester.getSize(icon), const Size(13, 13));
      expect(icon.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    }

    status();
    await resize(tester, const Size(800, 700));
    status();
    await resize(tester, const Size(400, 560));
    status();
    final back = find.byTooltip('Back');
    expect(tester.getRect(back).top, greaterThan(34));
    await tester.tap(back);
    await lists.settleLists(tester);
    expect(row('Alice').hitTestable(), findsOneWidget);
    await close(tester);
  });

  testWidgets('红绿灯的位置上没有任何能点的东西，也没有文字', (tester) async {
    // 实测三个按钮在 19～79 × 19～33，外面留 2
    const lights = Rect.fromLTRB(17, 17, 81, 35);
    Future<void> clear(String page) async {
      for (var x = lights.left; x <= lights.right; x += 4) {
        for (var y = lights.top; y <= lights.bottom; y += 3) {
          expect(await window(tester, 'target', [x, y]), 'blank',
              reason: '$page ($x, $y)');
        }
      }
      for (final e in find.byType(RichText).hitTestable().evaluate()) {
        final rect = tester.getRect(find.byWidget(e.widget));
        expect(rect.overlaps(lights), isFalse, reason: '$page ${e.widget}');
      }
      expect(tester.takeException(), isNull, reason: page);
    }

    for (final size in const [
      Size(1298, 779),
      Size(800, 700),
      Size(400, 560),
    ]) {
      await show(tester, size: size);
      for (final name in ['通话', '设置', '联系人', '聊天']) {
        await tab(tester, name);
        await clear('$size $name');
      }
      await tester.tap(find.text('已归档的聊天'));
      await lists.settleLists(tester);
      await clear('$size 归档');
      await tester.tap(find.byTooltip('Back').hitTestable());
      await lists.settleLists(tester);
      await tester.tap(find.text('搜索 (⌘K)'));
      await lists.settleLists(tester);
      await clear('$size 搜索');
      await tester.enterText(find.byType(TextField).hitTestable(), 'Alice');
      await lists.settleLists(tester);
      await clear('$size 搜索有内容');
      await tester.tap(find.byTooltip('Back').hitTestable());
      await lists.settleLists(tester);
      await tab(tester, '联系人');
      await tester.tap(find.text('新的好友'));
      await lists.settleLists(tester);
      await clear('$size 新的好友');
      await tab(tester, '聊天');
      await openAlice(tester);
      await clear('$size 聊天页');
      await close(tester);
    }
  });

  for (final (name, theme) in [
    ('经典蓝', AppSkin.classicBlueTheme()),
    ('夜间', AppSkin.classicNightTheme()),
  ]) {
    testWidgets('$name：置顶行和普通行选中后都变成选中色底、白字', (tester) async {
      await show(tester, theme: theme);
      Future<Color> background(Finder f) async {
        // 头像和文字之间没有内容的一点
        final at = tester.getRect(f).topLeft + const Offset(64, 35);
        late Color color;
        await tester.runAsync(() async {
          final image = await (_shot.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage();
          final bytes = (await image.toByteData())!;
          final i = (at.dy.round() * image.width + at.dx.round()) * 4;
          color = Color.fromARGB(255, bytes.getUint8(i), bytes.getUint8(i + 1),
              bytes.getUint8(i + 2));
          image.dispose();
        });
        return color;
      }

      // 「产品讨论组」是置顶的
      for (final chat in ['产品讨论组', 'Alice']) {
        Color text() => tester
            .widget<Text>(find.descendant(of: row(chat), matching: find.text(chat)))
            .style!
            .color!;
        final before = await background(row(chat));
        final beforeText = text();
        await tester.tap(row(chat));
        await lists.settleLists(tester);
        final after = await background(row(chat));
        expect(after, isNot(before), reason: chat);
        expect(after.toARGB32(), TgMac.selectedRow(theme).toARGB32(),
            reason: chat);
        expect(text(), Colors.white, reason: chat);
        if (theme.brightness == Brightness.light) {
          expect(beforeText, isNot(Colors.white));
        }
        expect(desktopRowForeground(tester.element(find.text('Bob').first)),
            isNull);
      }
      await close(tester);
    });

    testWidgets('$name：顶栏名字和副标题在背景上的对比度不低于 4.5', (tester) async {
      await show(tester, theme: theme);
      await openAlice(tester);
      final palette = ChatWallpaperPalette.of(theme)!;
      double contrast(Color a, Color b) {
        final l = [a.computeLuminance(), b.computeLuminance()]..sort();
        return (l[1] + 0.05) / (l[0] + 0.05);
      }

      // 界面上实际用的底色和文字颜色，不抄常量
      Color fill(Finder surface) => tester
          .widgetList<DecoratedBox>(find.descendant(
              of: surface, matching: find.byType(DecoratedBox)))
          .map((b) => b.decoration)
          .whereType<BoxDecoration>()
          .firstWhere((d) => d.color != null)
          .color!;
      var checked = 0;
      void check(Finder surface) {
        final back = fill(surface);
        final texts =
            find.descendant(of: surface, matching: find.byType(RichText));
        for (final e in texts.evaluate()) {
          final at = tester.getCenter(find.byWidget(e.widget));
          final behind = Color.alphaBlend(
              back, palette.colorAt(at.dx / 1298, at.dy / 779));
          (e.widget as RichText).text.visitChildren((span) {
            final color = span.style?.color;
            final content = (span as TextSpan).text ?? '';
            // 图标、角标和头像里的字不算
            if (color == null ||
                content.isEmpty ||
                content.runes.first >= 0xE000 && content.runes.first < 0xF900 ||
                e.findAncestorWidgetOfExactType<Badge>()?.label != null &&
                    int.tryParse(content) != null ||
                e.findAncestorWidgetOfExactType<SkinAvatar>() != null) {
              return true;
            }
            checked++;
            expect(contrast(color, behind), greaterThanOrEqualTo(4.5),
                reason: '「$content」$color 在 $behind 上');
            return true;
          });
        }
      }

      final capsule = find
          .descendant(
              of: find.byType(ChatDesktopHeader),
              matching: find.byType(GlassSurface))
          .first;
      check(capsule);
      expect(checked, 2, reason: '名字、在线');
      // 加密状态只剩图标，三种颜色都要看得清（图形的标准是 3）
      final at = tester.getCenter(find.byType(ChatSecurityIcon));
      final behind = Color.alphaBlend(
          fill(capsule), palette.colorAt(at.dx / 1298, at.dy / 779));
      final colors = TgChatColors.forTheme(theme);
      for (final color in [
        colors.glassSecondary,
        colors.glassVerified,
        colors.glassWarning,
      ]) {
        expect(contrast(color, behind), greaterThanOrEqualTo(3),
            reason: '$color 在 $behind 上');
      }
      await close(tester);
    });
  }

  testWidgets('标签条：四个图标都有悬停提示和读屏文字，未读念出数量', (tester) async {
    await show(tester);
    for (final name in ['联系人', '通话', '聊天', '设置']) {
      expect(find.byTooltip(name), findsOneWidget);
      final node = tester.getSemantics(find.ancestor(
          of: find.byTooltip(name), matching: find.byType(MergeSemantics)));
      expect(node.getSemanticsData().tooltip, name);
    }
    // 悬浮条不会盖住最后一行
    final list = find.byType(ChatListRow);
    await tester.drag(find.byType(CustomScrollView).first, const Offset(0, -3000));
    await lists.settleLists(tester);
    expect(tester.getRect(list.last).bottom, lessThanOrEqualTo(707));
    await close(tester);
  });

  testWidgets('顶部条里拖分隔线：归它自己；被作废时宽度不变，也不写存储', (tester) async {
    await show(tester);
    final divider = find.byKey(const ValueKey('desktop_divider'));
    final start = Offset(tester.getCenter(divider).dx, 30);
    double width() => tester.getSize(find.byKey(DesktopNav.masterKey)).width;
    expect(await window(tester, 'target', [start.dx, start.dy]), 'drag');
    final box = Hive.box(AppConfig.settingsBox);
    final gesture =
        await tester.startGesture(start, kind: ui.PointerDeviceKind.mouse);
    await window(tester, 'cancel');
    await gesture.up();
    await tester.pumpAndSettle();
    expect(width(), 316);
    expect(box.containsKey('desktop_left_width'), isFalse);
    // 真的拖才变
    await tester.dragFrom(start, const Offset(60, 0),
        kind: ui.PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(width(), greaterThan(340));
    expect(box.containsKey('desktop_left_width'), isTrue);
    await close(tester);
  });

  testWidgets('顶部条里的滚动条：归它自己，作废后聊天不跳', (tester) async {
    FakeMessages.extra = 80;
    addTearDown(() => FakeMessages.extra = 0);
    await show(tester);
    await openAlice(tester);
    final list = find.descendant(
        of: find.byType(ChatScreen), matching: find.byType(ListView));
    final position = tester
        .state<ScrollableState>(
            find.descendant(of: list, matching: find.byType(Scrollable)).first)
        .position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    position.jumpTo(position.maxScrollExtent);
    final at = Offset(tester.getRect(list).right - 4, 30);
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: at);
    await lists.settleLists(tester);
    final before = position.pixels;
    expect(before, greaterThan(500));
    expect(await window(tester, 'target', [at.dx, at.dy]), 'drag');
    await mouse.down(at);
    await window(tester, 'cancel');
    await mouse.up();
    await lists.settleLists(tester);
    expect(position.pixels, before);
    await mouse.removePointer();
    await close(tester);
  },
      // 滚动条只在电脑平台上有
      variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('按住按钮改成拖窗口：作废后松开不算点击', (tester) async {
    await show(tester);
    final gesture =
        await tester.startGesture(tester.getCenter(find.byTooltip('新建对话')));
    await tester.pump(const Duration(milliseconds: 50));
    await window(tester, 'cancel');
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('新建对话'), findsNothing);
    await tester.tap(find.byTooltip('新建对话'));
    await tester.pumpAndSettle();
    expect(find.text('新建对话'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await close(tester);
  });

  testWidgets('弹出的卡片在右栏中间；放不下时在窗口中间，不超出窗口', (tester) async {
    for (final (size, center) in [
      (const Size(1298, 779), (324 + 1298) / 2),
      (const Size(1000, 696), (324 + 1000) / 2),
      (const Size(400, 560), 200.0),
    ]) {
      await show(tester, size: size);
      await tester.tap(find.byTooltip('新建对话'));
      await tester.pumpAndSettle();
      final sheet = tester.getRect(find.byType(NewChatScreen));
      expect(sheet.center.dx, closeTo(center, 1), reason: '$size');
      expect(sheet.left, greaterThanOrEqualTo(20), reason: '$size');
      expect(sheet.right, lessThanOrEqualTo(size.width - 20));
      await close(tester);
    }
  });

  testWidgets('新联系人：小卡片高度跟着内容走，按钮在下面，没填用户名不能点', (tester) async {
    await show(tester);
    await tester.tap(find.byTooltip('新建对话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建联系人'));
    await tester.pumpAndSettle();
    expect(find.byType(NewChatScreen), findsNothing);
    final page = find.byType(NewContactScreen);
    Rect card() => tester.getRect(page);
    final before = card();
    expect(before.width, 320);
    expect(before.height, inInclusiveRange(200, 260));
    expect(before.center.dx, closeTo((324 + 1298) / 2, 1));
    expect(find.descendant(of: page, matching: find.byIcon(Icons.check_rounded)),
        findsNothing);
    final button = find.descendant(
        of: page, matching: find.widgetWithText(ElevatedButton, '添加好友'));
    expect(tester.widget<ElevatedButton>(button).onPressed, isNull);
    final fields =
        find.descendant(of: page, matching: find.byType(TextField));
    expect(tester.getRect(button).top,
        greaterThan(tester.getRect(fields.last).bottom));
    await tester.enterText(fields.first, 'nobody');
    await tester.pump();
    expect(tester.widget<ElevatedButton>(button).onPressed, isNotNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(page, findsNothing);
    await close(tester);
  });

  testWidgets('顶部条：按钮、输入框、空白分得清', (tester) async {
    await show(tester);
    await openAlice(tester);
    Future<Object?> at(Offset p) => window(tester, 'target', [p.dx, p.dy]);

    // 红绿灯下面、中栏标题旁、两个胶囊之间的聊天区、窗口上边的缝隙
    for (final p in const [
      Offset(49, 38),
      Offset(70, 57),
      Offset(900, 30),
      Offset(256, 3)
    ]) {
      expect(await at(p), 'blank', reason: '$p');
    }
    expect(await at(tester.getCenter(find.byTooltip('新建对话'))), 'control');
    for (final f in find.byType(ChatHeaderAction).evaluate()) {
      expect(await at(tester.getCenter(find.byWidget(f.widget))), 'control');
    }
    expect(await at(const Offset(500, 32)), 'control', reason: '标题胶囊');
    expect(await at(tester.getCenter(find.byType(TextField))), 'text');
    await close(tester);
  });

  for (final (name, theme) in [
    ('经典蓝', AppSkin.classicBlueTheme()),
    ('夜间', AppSkin.classicNightTheme()),
  ]) {
    testWidgets('$name：选没选会话背景都一样，图案淡淡的', (tester) async {
      await show(tester, theme: theme);
      final palette = ChatWallpaperPalette.of(theme)!;
      /// 右栏空白处和纯渐变相差最多的一点，三个色道取最大。
      Future<(double, List<int>)> pattern() async {
        var most = 0.0;
        final pixels = <int>[];
        await tester.runAsync(() async {
          final image = await (_shot.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage();
          final bytes = (await image.toByteData())!;
          for (var y = 100; y < 300; y++) {
            for (var x = 700; x < 1280; x++) {
              final i = (y * image.width + x) * 4;
              pixels.add(bytes.getUint32(i));
              final plain = palette.colorAt(x / 1298, y / 779);
              for (final (c, v) in [plain.r, plain.g, plain.b].indexed) {
                final d = (bytes.getUint8(i + c) - v * 255).abs();
                if (d > most) most = d;
              }
            }
          }
          image.dispose();
        });
        return (most, pixels);
      }

      final (_, before) = await pattern();
      await openAlice(tester);
      final (faint, after) = await pattern();
      expect(listEquals(before, after), isTrue, reason: '点开聊天时背景不变');
      // 渐变本身有不到 3 的取整误差
      expect(faint, greaterThan(4));
      expect(faint, lessThan(16), reason: '不抢眼');
      await close(tester);
    });
  }

  testWidgets('手机聊天页的图案不减淡', (tester) async {
    DesktopLayout.debugOverride = false;
    await show(tester, size: const Size(390, 844));
    await tester.tap(find.text('Alice'));
    await lists.settleLists(tester);
    final painter = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((p) => p.painter)
        .whereType<ChatWallpaperPainter>()
        .single;
    expect(painter.patternOpacity, 1);
    await close(tester);
  });

  testWidgets('整窗只有一份背景，切会话、滚动都不重画', (tester) async {
    FakeMessages.extra = 80;
    addTearDown(() => FakeMessages.extra = 0);
    await show(tester);
    await openAlice(tester);
    final wallpaper = find.byWidgetPredicate((w) =>
        w is CustomPaint && w.painter is ChatWallpaperPainter);
    expect(wallpaper, findsOneWidget);
    expect(tester.getSize(wallpaper), const Size(1298, 779));
    expect(find.byType(DesktopShell), findsOneWidget);
    final background = tester.renderObject(wallpaper);
    var paints = 0;
    debugOnProfilePaint = (object) {
      if (identical(object, background)) paints++;
    };
    final list = find.descendant(
        of: find.byType(ChatScreen), matching: find.byType(ListView));
    final position = tester
        .state<ScrollableState>(
            find.descendant(of: list, matching: find.byType(Scrollable)).first)
        .position;
    await tester.drag(list, const Offset(0, 120));
    await tester.pump();
    expect(position.pixels, greaterThan(50));
    await tester.drag(
        find.byType(CustomScrollView).first, const Offset(0, -200));
    await lists.settleLists(tester);
    await tester.tap(find.byType(ChatListRow).hitTestable().last);
    await lists.settleLists(tester);
    final unchanged = paints;
    background.markNeedsPaint();
    await tester.pump();
    debugOnProfilePaint = null;
    expect(unchanged, 0);
    expect(paints, greaterThan(0), reason: '计数方法本身有效');
    expect(wallpaper, findsOneWidget);
    expect(PatternTile.liveCount, 1);
    await close(tester);
  });

  final shots = Platform.environment['MAC_SHOTS'];
  final fonts = Platform.environment['MAC_FONTS'];
  testWidgets('截图', (tester) async {
    await tester.runAsync(() async {
      Future<void> font(String family, List<String> files) async {
        final loader = FontLoader(family);
        for (final f in files) {
          loader.addFont(
              File(f).readAsBytes().then((b) => ByteData.sublistView(b)));
        }
        await loader.load();
      }

      for (final f in ['SF', 'PF']) {
        await font(f, [for (final w in [400, 500, 600]) '$fonts/$f$w.ttf']);
      }
      await font('MaterialIcons', [
        '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf'
      ]);
    });
    debugDisableShadows = false;
    Future<void> shoot(String name) => tester.runAsync(() async {
          final image = await (_shot.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage(pixelRatio: 2);
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$shots/$name.png').writeAsBytes(png!.buffer.asUint8List());
        });
    for (final (skin, base) in [
      ('蓝', AppSkin.classicBlueTheme()),
      ('夜', AppSkin.classicNightTheme()),
    ]) {
      final theme = base.copyWith(
          textTheme: base.textTheme
              .apply(fontFamily: 'SF', fontFamilyFallback: ['PF']),
          primaryTextTheme: base.primaryTextTheme
              .apply(fontFamily: 'SF', fontFamilyFallback: ['PF']));
      await show(tester, theme: theme);
      await shoot('$skin-空');
      await openAlice(tester);
      await shoot('$skin-聊天');
      await tester.tap(find.byIcon(Icons.emoji_emotions_outlined));
      await lists.settleLists(tester);
      await shoot('$skin-表情');
      await tester.tap(find.byIcon(Icons.keyboard));
      await lists.settleLists(tester);
      await tester.tap(find.descendant(
          of: find.byType(ChatDesktopHeader), matching: find.text('Alice')));
      await lists.settleLists(tester);
      await shoot('$skin-资料');
      await tester.tap(find.byType(SettingsBackButton));
      await lists.settleLists(tester);
      await tab(tester, '联系人');
      await shoot('$skin-联系人');
      await tab(tester, '通话');
      await shoot('$skin-通话');
      await tab(tester, '设置');
      await tester.tap(find.widgetWithText(SettingsRow, '外观'));
      await lists.settleLists(tester);
      await shoot('$skin-设置');
      await tab(tester, '聊天');
      await openAlice(tester);
      for (final size in const [
        Size(1100, 720),
        Size(800, 700),
        Size(400, 560),
        Size(2200, 1200)
      ]) {
        await resize(tester, size);
        await shoot('$skin-${size.width.toInt()}');
      }
      await close(tester);
    }
    debugDisableShadows = true;
  }, skip: shots == null || fonts == null);
}
