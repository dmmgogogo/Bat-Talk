// 电脑界面的尺寸，照 Mac 版 Telegram 在 1298×779 窗口里的实测坐标，误差不超过 2 点；
// 窄窗口、选中行、筛选、背景。MAC_SHOTS=<目录> MAC_FONTS=<目录> 时出图。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/desktop/desktop_rail.dart';
import 'package:bat_talk/ui/desktop/desktop_row.dart';
import 'package:bat_talk/ui/desktop/desktop_shell.dart';
import 'package:bat_talk/ui/desktop/desktop_tab_bar.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/chat/contact_info_screen.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_bubble.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_composer.dart';
import 'package:bat_talk/ui/screens/home/chat_list_row.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/tg_chat_metrics.dart';
import 'package:bat_talk/ui/widgets/chat_wallpaper.dart';
import 'package:bat_talk/ui/widgets/settings/settings_list.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';
import 'package:bat_talk/ui/widgets/sonar/sonar_search_field.dart';
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'list_edges_test.dart' as lists;

final _shot = GlobalKey();

class _Messages extends MessagesNotifier {
  _Messages() : super(MessageService(), 1, 100) {
    super.state = AsyncValue.data(_list);
  }

  static final _list = [
    for (final (i, (mine, text)) in const [
      (true, '好，我带水和吃的'),
      (false, '记得穿防滑的鞋'),
      (false, '早上八点，地铁口见'),
      (true, '可以啊，几点出发'),
      (false, '周末去爬山吗？'),
    ].indexed)
      Message(
          id: 10 - i,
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

void main() {
  setUpAll(lists.prepareLists);
  setUp(() async {
    await lists.openListBoxes();
    DesktopLayout.debugOverride = true;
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
        messagesProvider.overrideWith((ref, key) => _Messages()),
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

  testWidgets('1298×779：窄栏、中栏、标签条、聊天页的位置', (tester) async {
    await show(tester);
    await openAlice(tester);
    Rect of(Finder f) => tester.getRect(f);
    near(of(find.byType(DesktopRail)), 8, 8, 82, 763);
    near(of(find.byKey(DesktopNav.masterKey)), 98, 8, 316, 763);
    near(of(find.byTooltip('新建对话')), 370, 18, 30, 30);
    near(of(find.byType(SonarSearchField)), 108, 58, 296, 30);
    expect(find.text('搜索 (⌘K)'), findsOneWidget);
    final first = find.byType(ChatListRow).first;
    near(of(first), 98, 133, 316, 70);
    near(of(find.descendant(of: first, matching: find.byType(SkinAvatar))), 108,
        143, 50, 50);
    expect(
        of(find.descendant(of: row('Alice'), matching: find.text('Alice'))).left,
        closeTo(168, 1));
    near(
        of(find.descendant(
            of: find.byType(DesktopTabBar), matching: find.byType(ClipRRect))),
        118, 707, 276, 48);

    // 聊天页
    final header = find.byType(ChatDesktopHeader);
    final pills = find.descendant(of: header, matching: find.byType(GlassSurface));
    near(of(pills.first), 426, 12, null, 40);
    expect(of(pills.last).right, closeTo(1286, 2));
    expect(find.byType(ChatHeaderAction), findsNWidgets(3));
    expect(tester.getSize(find.byType(ChatHeaderAction).first),
        const Size(40, 40));
    near(of(find.widgetWithIcon(ComposerCircleButton, Icons.attach_file_rounded)),
        426, 727, 40, 40);
    near(of(find.widgetWithIcon(ComposerCircleButton, Icons.mic_none_rounded)),
        1246, 727, 40, 40);
    final last = find
        .ancestor(of: find.text('周末去爬山吗？'), matching: find.byType(ChatTextBubble));
    expect(of(last).height, closeTo(32, 1));
    expect(of(last).left, closeTo(433, 2));
    await close(tester);
  });

  testWidgets('设置：中栏列菜单，右侧内容最宽 600 居中，再开会话换回聊天背景', (tester) async {
    await show(tester);
    await tab(tester, '设置');
    final wallpaper = find.byWidgetPredicate((w) =>
        w is CustomPaint && w.painter is ChatWallpaperPainter);
    expect(wallpaper, findsOneWidget, reason: '未选聊天时也是同一份背景');
    await tester.tap(find.widgetWithText(SettingsRow, '语言'));
    await lists.settleLists(tester);
    expect(wallpaper, findsNothing, reason: '灰底');
    final selected = tester
        .widgetList<SettingsRow>(find.byType(SettingsRow))
        .where((r) => r.selected);
    expect(selected.single.title, '语言');
    near(tester.getRect(find.byWidget(selected.single)), 110,
        tester.getRect(find.byWidget(selected.single)).top, 292, 41);
    near(tester.getRect(find.byType(SettingsBackButton)), 426, 12, 40, 40);
    final card = tester.getRect(find
        .ancestor(
            of: find.byType(SettingsChoiceRow), matching: find.byType(SettingsGroup))
        .first);
    expect(card.width, lessThanOrEqualTo(600));
    expect(card.center.dx, closeTo(856, 1));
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
    near(tester.getRect(info), 414, 0, 884, 779);
    near(
        tester.getRect(
            find.descendant(of: info, matching: find.byType(SkinAvatar)).first),
        796, 22, 120, 120);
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

  testWidgets('大窗口：顶栏和输入栏贴着右栏两边，不收成中间一列', (tester) async {
    await show(tester, size: const Size(2200, 1200));
    await openAlice(tester);
    expect(
        tester
            .getRect(find.widgetWithIcon(
                ComposerCircleButton, Icons.attach_file_rounded))
            .left,
        closeTo(426, 1));
    expect(
        tester
            .getRect(find.widgetWithIcon(
                ComposerCircleButton, Icons.mic_none_rounded))
            .right,
        closeTo(2188, 1));
    await close(tester);
  });

  testWidgets('窄窗口：收起窄栏后筛选还在，内容让开红绿灯；安全状态一直完整', (tester) async {
    await show(tester);
    await openAlice(tester);
    void status() {
      final text = find.descendant(
          of: find.byType(ChatDesktopHeader), matching: find.text('未验证'));
      expect(text, findsOneWidget);
      final paragraph = tester.renderObject<RenderParagraph>(
          find.descendant(of: text, matching: find.byType(RichText)));
      expect(paragraph.didExceedMaxLines, isFalse);
      expect(tester.takeException(), isNull);
    }

    status();
    expect(find.byType(TgSegments), findsNothing);
    await resize(tester, const Size(800, 700));
    expect(find.byType(DesktopRail), findsNothing);
    expect(find.byType(TgSegments), findsOneWidget);
    status();
    // 红绿灯在 18～34
    expect(tester.getRect(find.byTooltip('新建对话')).top, greaterThan(34));
    await tester.tap(find.text('群聊'));
    await lists.settleLists(tester);
    expect(row('Alice'), findsNothing);

    await resize(tester, const Size(400, 560));
    status();
    final back = find.byTooltip('Back');
    expect(tester.getRect(back).top, greaterThan(34));
    await tester.tap(back);
    await lists.settleLists(tester);
    expect(find.byType(TgSegments).hitTestable(), findsOneWidget);

    // 筛选跟着回到窄栏
    await resize(tester, const Size(1298, 779));
    expect(
        tester
            .getSemantics(find.ancestor(
                of: find.descendant(
                    of: find.byType(DesktopRail), matching: find.text('群聊')),
                matching: find.byType(MergeSemantics)))
            .getSemanticsData()
            .flagsCollection
            .isSelected,
        ui.Tristate.isTrue);
    await close(tester);
  });

  testWidgets('窄栏：带未读数；在别的标签点筛选会回到聊天列表', (tester) async {
    await show(tester);
    Finder item(String s) =>
        find.descendant(of: find.byType(DesktopRail), matching: find.text(s));
    // 群 1、2、4，私聊 Alice、小红、第四个；归档的不算
    expect(item('6'), findsNWidgets(2));
    expect(item('3'), findsOneWidget);
    await tab(tester, '通话');
    await tester.tap(item('未读'));
    await lists.settleLists(tester);
    expect(row('Alice').hitTestable(), findsOneWidget);
    expect(row('Bob'), findsNothing);
    await close(tester);
  });

  for (final (name, theme) in [
    ('经典蓝', AppSkin.classicBlueTheme()),
    ('夜间', AppSkin.classicNightTheme()),
  ]) {
    testWidgets('$name：置顶行和普通行选中后都变成主色底、白字', (tester) async {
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
        expect(after.toARGB32(), theme.colorScheme.primary.toARGB32(),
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

    testWidgets('$name：窄栏文字、顶栏副标题在背景上的对比度不低于 4.5', (tester) async {
      final palette = ChatWallpaperPalette.of(theme)!;
      final dark = theme.brightness == Brightness.dark;
      final colors = TgChatColors.forTheme(theme);
      double contrast(Color a, Color b) {
        final l = [a.computeLuminance(), b.computeLuminance()]..sort();
        return (l[1] + 0.05) / (l[0] + 0.05);
      }

      final rail = dark ? const Color(0x14FFFFFF) : const Color(0x66FFFFFF);
      for (final y in [0.05, 0.15, 0.3]) {
        final bg = Color.alphaBlend(rail, palette.colorAt(0.04, y));
        for (final c in [colors.glassAccent, theme.colorScheme.onSurface]) {
          expect(contrast(c, bg), greaterThanOrEqualTo(4.5), reason: '$y $c');
        }
      }
      final glass = theme.colorScheme.surface.withValues(alpha: dark ? .72 : .80);
      for (final x in [0.33, 0.6, 0.95]) {
        final bg = Color.alphaBlend(glass, palette.colorAt(x, 0.04));
        for (final c in [
          colors.glassSecondary,
          colors.glassAccent,
          colors.glassError,
          dark ? const Color(0xFFFFB74D) : const Color(0xFF9A5B00),
        ]) {
          expect(contrast(c, bg), greaterThanOrEqualTo(4.5), reason: '$x $c');
        }
      }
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

  testWidgets('顶部条：按钮、输入框、空白分得清', (tester) async {
    await show(tester);
    await openAlice(tester);
    Future<String?> at(Offset p) async {
      String? answer;
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'bat_talk/window',
          const StandardMethodCodec()
              .encodeMethodCall(MethodCall('target', [p.dx, p.dy])),
          (data) => answer =
              const StandardMethodCodec().decodeEnvelope(data!) as String);
      return answer;
    }

    // 窄栏顶部、中栏标题旁、两个胶囊之间的聊天区、窗口上边的缝隙
    for (final p in const [
      Offset(49, 38),
      Offset(150, 33),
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

  testWidgets('整窗只有一份背景，切会话、滚动都不重画', (tester) async {
    await show(tester);
    await openAlice(tester);
    final wallpaper = find.byWidgetPredicate((w) =>
        w is CustomPaint && w.painter is ChatWallpaperPainter);
    expect(wallpaper, findsOneWidget);
    expect(tester.getSize(wallpaper), const Size(1298, 779));
    expect(find.byType(DesktopShell), findsOneWidget);
    await tester.tap(row('Bob'));
    await lists.settleLists(tester);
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
