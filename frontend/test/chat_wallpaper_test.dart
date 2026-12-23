// 聊天背景和开关：图案、渐变固定不动、缓存释放、背景上文字的对比度，开关的读屏和键盘操作。
import 'dart:math' as math;
import 'dart:ui' show ImageByteFormat;

import 'package:bat_talk/ui/screens/chat/widgets/chat_bubble.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_composer.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/tg_chat_metrics.dart';
import 'package:bat_talk/ui/theme/tg_metrics.dart';
import 'package:bat_talk/ui/widgets/chat_wallpaper.dart';
import 'package:bat_talk/ui/widgets/empty_state.dart';
import 'package:bat_talk/ui/widgets/settings/settings_list.dart';
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

double contrast(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

void main() {
  final skins = {
    ChatWallpaperPalette.light: AppSkin.classicBlueTheme(),
    ChatWallpaperPalette.night: AppSkin.classicNightTheme(),
  };

  ChatWallpaperPainter painter(WidgetTester tester) => tester
      .widgetList<CustomPaint>(find.byType(CustomPaint))
      .map((p) => p.painter)
      .whereType<ChatWallpaperPainter>()
      .single;

  Widget page(ThemeData theme, {Widget? body, Key? key}) => MaterialApp(
        theme: theme,
        themeAnimationDuration: Duration.zero,
        home: Scaffold(
          key: key,
          body: ChatWallpaper(child: body ?? const SizedBox.expand()),
        ),
      );

  test('至少 16 种图案，每种都画在 100×100 以内', () {
    expect(chatDoodles.length, greaterThanOrEqualTo(16));
    expect(chatDoodles.values.toSet().length, chatDoodles.length);
    for (final MapEntry(:key, :value) in chatDoodles.entries) {
      final bounds = doodlePath(value).getBounds();
      expect(const Rect.fromLTRB(-2, -2, 102, 102).expandToInclude(bounds),
          const Rect.fromLTRB(-2, -2, 102, 102),
          reason: '$key $bounds');
      expect(bounds.longestSide, greaterThan(60), reason: key);
    }
  });

  testWidgets('图案真的画出来了，疏密均匀', (tester) async {
    final tile = PatternTile.acquire(ChatWallpaperPalette.light, 1);
    final (width, height) = (tile.image.width, tile.image.height);
    final data = (await tester.runAsync(
        () => tile.image.toByteData(format: ImageByteFormat.rawRgba)))!;
    tile.release();
    // 分成 4×6 块，每块里有线条的像素占比
    const columns = 4, rows = 6;
    final inked = List.filled(columns * rows, 0);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        if (data.getUint8((y * width + x) * 4 + 3) > 20) {
          inked[y * rows ~/ height * columns + x * columns ~/ width]++;
        }
      }
    }
    final area = width * height / inked.length;
    for (final (i, count) in inked.indexed) {
      expect(count / area, inInclusiveRange(0.045, 0.2), reason: '第 $i 块');
    }
  });

  testWidgets('键盘弹出时背景不压扁', (tester) async {
    tester.view
      ..physicalSize = const Size(780, 1688)
      ..devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(page(skins.values.first));
    expect(painter(tester).fullHeight, 844);
    for (final keyboard in [200.0, 600.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      await tester.pump();
      expect(tester.getSize(find.byType(ChatWallpaper)).height,
          844 - keyboard / 2);
      expect(painter(tester).fullHeight, 844);
    }
  });

  testWidgets('滚动消息、外层重建都不重画背景', (tester) async {
    late StateSetter rebuild;
    await tester.pumpWidget(StatefulBuilder(builder: (_, set) {
      rebuild = set;
      return page(skins.values.first,
          body: ListView(children: [
            for (var i = 0; i < 60; i++) SizedBox(height: 50, child: Text('$i')),
          ]));
    }));
    final background = tester.renderObject(find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is ChatWallpaperPainter));
    var paints = 0;
    debugOnProfilePaint = (object) {
      if (identical(object, background)) paints++;
    };
    await tester.drag(find.byType(ListView), const Offset(0, -300));
    await tester.pump();
    rebuild(() {});
    await tester.pump();
    final unchanged = paints;
    background.markNeedsPaint();
    await tester.pump();
    debugOnProfilePaint = null;
    expect(find.text('0'), findsNothing);
    expect(unchanged, 0);
    expect(paints, greaterThan(0)); // 计数方法本身有效
  });

  testWidgets('换皮肤换图案，旧的释放；改窗口大小沿用；全部关掉后不留', (tester) async {
    addTearDown(tester.view.reset);
    await tester.pumpWidget(page(skins[ChatWallpaperPalette.light]!));
    final first = painter(tester);
    expect(first.palette, ChatWallpaperPalette.light);

    tester.view.physicalSize = const Size(5000, 2800);
    await tester.pump();
    expect(identical(painter(tester).tile, first.tile), isTrue);

    await tester.pumpWidget(page(skins[ChatWallpaperPalette.night]!));
    expect(painter(tester).palette, ChatWallpaperPalette.night);
    expect(first.tile.image.debugDisposed, isTrue);

    // 从窗口拖到另一块屏幕
    final second = painter(tester).tile;
    tester.view.devicePixelRatio = 2;
    await tester.pump();
    expect(painter(tester).tile.ratio, 2);
    expect(second.image.debugDisposed, isTrue);

    // 两处共用一份，关掉一处不影响另一处
    final shared = painter(tester).tile;
    final other = PatternTile.acquire(ChatWallpaperPalette.night, 2);
    expect(identical(other, shared), isTrue);
    other.release();
    expect(shared.image.debugDisposed, isFalse);

    await tester.pumpWidget(const SizedBox());
    expect(shared.image.debugDisposed, isTrue);
    expect(PatternTile.liveCount, 0);
  });

  for (final MapEntry(key: palette, value: theme) in skins.entries) {
    testWidgets('${palette.name}：背景上的文字对比度不低于 4.5', (tester) async {
      final colors = TgChatColors.forTheme(theme);
      final cs = theme.colorScheme;
      // 底色从真实部件里取
      await tester.pumpWidget(MaterialApp(
        theme: theme,
        home: const Stack(children: [
          GlassSurface(child: SizedBox.square(dimension: 40)),
          ChatBubbleTimeOverlay(child: SizedBox()),
        ]),
      ));
      Color colorIn(Type type) => tester
          .widgetList<DecoratedBox>(find.descendant(
              of: find.byType(type), matching: find.byType(DecoratedBox)))
          .map((box) => (box.decoration as BoxDecoration).color)
          .nonNulls
          .single;
      final glass = colorIn(GlassSurface);
      final overlay = colorIn(ChatBubbleTimeOverlay);
      final lowest = <String, double>{};
      for (var y = 0.0; y <= 1; y += 0.05) {
        for (var x = 0.0; x <= 1; x += 0.05) {
          final plain = palette.colorAt(x, y);
          // 有线条的地方也要看得清
          for (final back in [plain, Color.alphaBlend(palette.line, plain)]) {
            void check(String name, Color text, [Color? over]) {
              final ratio = contrast(
                  text, over == null ? back : Color.alphaBlend(over, back));
              lowest[name] = math.min(lowest[name] ?? 99, ratio);
            }

            check('直接压在背景上的正文', cs.onSurface);
            check('日期胶囊', Colors.white, colors.datePill);
            check('警告标注', Colors.white, colors.warningPill);
            check('贴纸时间', Colors.white, overlay);
            check('玻璃上的正文', cs.onSurface, glass);
            check('玻璃上的次要文字', colors.glassSecondary, glass);
            check('玻璃上的主色文字', colors.glassAccent, glass);
            check('玻璃上的警告', colors.glassError, glass);
          }
        }
      }
      for (final MapEntry(:key, :value) in lowest.entries) {
        expect(value, greaterThanOrEqualTo(4.5), reason: key);
      }
    });
  }

  testWidgets('空状态在聊天背景上用深底白字，别处不变', (tester) async {
    const empty = EmptyState(icon: Icons.chat, title: '标题', subtitle: '说明');
    Color? color(String text) => tester.widget<Text>(find.text(text)).style?.color;
    final theme = skins.values.first;
    await tester.pumpWidget(page(theme, body: empty));
    expect([color('标题'), color('说明')], [Colors.white, Colors.white]);
    await tester
        .pumpWidget(MaterialApp(theme: theme, home: const Scaffold(body: empty)));
    await tester.pumpAndSettle();
    expect([color('标题'), color('说明')],
        [theme.colorScheme.onSurface, theme.colorScheme.onSurfaceVariant]);
  });

  group('开关', () {
    late bool value;
    Future<void> show(WidgetTester tester, {bool row = false, bool on = true}) {
      value = false;
      return tester.pumpWidget(MaterialApp(
        theme: skins.values.first,
        home: Scaffold(
          body: Center(
            child: StatefulBuilder(builder: (_, set) {
              final change = on ? (bool v) => set(() => value = v) : null;
              return row
                  ? SettingsSwitchRow(
                      title: '提示音', value: value, onChanged: change)
                  : TgSwitch(value: value, onChanged: change);
            }),
          ),
        ),
      ));
    }

    testWidgets('尺寸、点按、左右拨', (tester) async {
      await show(tester);
      final finder = find.byType(TgSwitch);
      expect(tester.getSize(finder), Tg.switchSize);
      await tester.tap(finder);
      expect(value, isTrue);
      await tester.pumpAndSettle();
      await tester.drag(finder, const Offset(40, 0)); // 已经开着，往右拨不变
      expect(value, isTrue);
      await tester.drag(finder, const Offset(-40, 0));
      expect(value, isFalse);
    });

    testWidgets('键盘和读屏能用，停用时都不响应', (tester) async {
      final handle = tester.ensureSemantics();
      await show(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      expect(value, isTrue);
      await tester.pumpAndSettle();
      expect(
          tester.getSemantics(find.byType(TgSwitch)),
          matchesSemantics(
              hasToggledState: true,
              isToggled: true,
              hasEnabledState: true,
              isEnabled: true,
              isFocusable: true,
              isFocused: true,
              hasTapAction: true,
              hasFocusAction: true));

      await show(tester, on: false);
      await tester.tap(find.byType(TgSwitch));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      expect(value, isFalse);
      handle.dispose();
    });

    testWidgets('设置行：整行合成一项，点一次只切换一次', (tester) async {
      final handle = tester.ensureSemantics();
      await show(tester, row: true);
      final node = tester.getSemantics(find.byType(SettingsSwitchRow));
      expect(
          node,
          isSemantics(
              label: '提示音',
              hasToggledState: true,
              isToggled: false,
              hasTapAction: true));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(value, isTrue);
      await tester.tap(find.text('提示音'));
      await tester.pumpAndSettle();
      expect(value, isFalse);
      await tester.tap(find.byType(TgSwitch));
      expect(value, isTrue);
      handle.dispose();
    });
  });
}
