// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 气泡排版和尺寸：时间跟在末行还是另起一行，圆角和尾巴，设置页的行高和间距。
import 'package:bat_talk/ui/screens/chat/widgets/chat_bubble.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/settings/settings_info.dart';
import 'package:bat_talk/ui/theme/tg_chat_metrics.dart';
import 'package:bat_talk/ui/widgets/settings/settings_list.dart';
import 'package:bat_talk/ui/widgets/settings/settings_people.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> show(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(375, 667);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
        MaterialApp(theme: AppSkin.classicBlueTheme(), home: child));
  }

  Future<({Rect bubble, Rect text, Rect time})> bubble(
      WidgetTester tester, String text,
      {bool mine = false}) async {
    await show(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 285),
            child: ChatTextBubble(
              text: text,
              isMine: mine,
              time: ChatBubbleTime(
                  time: '09:41', color: Colors.grey, read: mine ? true : null),
            ),
          ),
        ));
    expect(tester.takeException(), isNull);
    return (
      bubble: tester.getRect(find.byType(ChatTextBubble)),
      text: tester.getRect(find.text(text)),
      time: tester.getRect(find.byType(ChatBubbleTime)),
    );
  }

  testWidgets('放得下时时间跟在末行后面，放不下另起一行，不和文字重叠', (tester) async {
    // 测试字体每个字宽 17，时间 5 个字宽 55
    final short = await bubble(tester, '一二三');
    expect(short.bubble.height, moreOrLessEquals(33.67, epsilon: 0.5));
    expect(short.text.left, 10);
    expect(short.time.left - short.text.right, moreOrLessEquals(7.5));
    expect(short.bubble.right - short.time.right, moreOrLessEquals(12));

    final mine = await bubble(tester, '一二三', mine: true);
    expect(mine.bubble.right - mine.time.right, moreOrLessEquals(8));

    final full = await bubble(tester, '一' * 14);
    expect(full.time.top, greaterThanOrEqualTo(full.text.bottom));
    expect(full.bubble.width, lessThanOrEqualTo(285));

    // 末行短：高度不变，时间在末行右边
    final wrapped = await bubble(tester, '一' * 17);
    expect(wrapped.time.bottom, moreOrLessEquals(wrapped.text.bottom));
    expect(wrapped.time.left, greaterThan(10 + 17 * 2));
  });

  testWidgets('从右往左写的文字、末尾是空行、空内容', (tester) async {
    final rtl = await bubble(tester, 'שלום');
    expect(rtl.time.top, greaterThanOrEqualTo(rtl.text.bottom));
    final blank = await bubble(tester, '一\n');
    expect(blank.time.bottom, lessThanOrEqualTo(blank.bubble.bottom));
    await bubble(tester, '');
  });

  testWidgets('系统字号放大三倍：时间不溢出，图片上的胶囊不裁字', (tester) async {
    const time =
        ChatBubbleTime(time: '09:41', color: Colors.white, read: true, note: '12 人已读');
    await show(
        tester,
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(3)),
          child: Column(children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 140),
              child: const ChatTextBubble(text: '一', isMine: true, time: time),
            ),
            const Stack(children: [
              SizedBox.square(dimension: 140),
              ChatBubbleTimeOverlay(child: time),
            ]),
          ]),
        ));
    expect(tester.takeException(), isNull);
    final overlay = find.byType(ChatBubbleTimeOverlay);
    final pill = tester.getRect(
        find.descendant(of: overlay, matching: find.byType(Container)));
    final inside = tester.getRect(
        find.descendant(of: overlay, matching: find.byType(ChatBubbleTime)));
    expect(pill.width, lessThanOrEqualTo(128));
    expect(pill.expandToInclude(inside), pill);

    // 放得下时胶囊跟着长高，不缩字
    await show(
        tester,
        const MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(3)),
          child: Center(
            child: Stack(children: [
              SizedBox.square(dimension: 300),
              ChatBubbleTimeOverlay(
                  child: ChatBubbleTime(time: '09:41', color: Colors.white)),
            ]),
          ),
        ));
    expect(tester.getSize(find.byType(Container)).height, greaterThan(38));
  });

  test('尾巴在自己那一侧伸出 5 点，连发的非末条没有', () {
    const rect = Rect.fromLTWH(100, 0, 200, 60);
    Rect of({required bool mine, required bool last}) =>
        ChatBubbleBorder(isMine: mine, run: (first: true, last: last))
            .getOuterPath(rect)
            .getBounds();
    expect(of(mine: false, last: true).left, moreOrLessEquals(95));
    expect(of(mine: false, last: true).right, moreOrLessEquals(300));
    expect(of(mine: true, last: true).right, moreOrLessEquals(305));
    expect(of(mine: true, last: true).left, moreOrLessEquals(100));
    expect(of(mine: true, last: false).right, moreOrLessEquals(300));
  });

  testWidgets('设置页：第一张卡片、行高、组间距', (tester) async {
    await show(
        tester,
        SettingsPage(title: '设置', children: [
          SettingsGroup(children: [
            SettingsRow(title: '甲', onTap: () {}),
            SettingsRow(title: '乙', onTap: () {}),
          ]),
          const SettingsGroup(
              footer: '说明', children: [SettingsRow(title: '丙')]),
          const SettingsGroup(children: [SettingsRow(title: '丁')]),
        ]));
    Rect row(String s) => tester.getRect(find.widgetWithText(SettingsRow, s));
    expect(row('甲').left, 16);
    // 顶栏 10 + 44，再空 30
    expect(row('甲').top, 84);
    expect(row('甲').height, 52);
    expect(row('乙').top - row('甲').bottom, 0, reason: '分隔线不占高度');
    expect(row('丙').top - row('乙').bottom, 35);
    expect(row('丁').top - row('丙').bottom, moreOrLessEquals(64.5));
  });

  testWidgets('成员行高 53，邀请行高 44', (tester) async {
    await show(
        tester,
        Material(
          child: Column(children: [
            SettingsActionRow(
                icon: Icons.add,
                title: '邀请',
                minHeight: TgChat.inviteRow,
                onTap: () {}),
            const SettingsPersonRow(seed: 'a', name: '甲', subtitle: '@a'),
          ]),
        ));
    expect(tester.getSize(find.byType(SettingsActionRow)).height, 44);
    expect(tester.getSize(find.byType(SettingsPersonRow)).height,
        moreOrLessEquals(53, epsilon: 0.6));
  });

  testWidgets('资料页：头像、按钮、第一张卡片的位置；滚过头像后顶栏显示名字', (tester) async {
    await show(
        tester,
        InfoPage(
          title: '小雨',
          header: const InfoHeader(
              avatar: SizedBox.square(dimension: 100, key: ValueKey('头像')),
              name: '林小雨',
              subtitle: '在线'),
          actions: [
            for (final s in ['一', '二', '三', '四'])
              (icon: Icons.call, label: s, onTap: (_) {})
          ],
          slivers: [
            SliverToBoxAdapter(
              child: SettingsGroup(children: [
                for (var i = 0; i < 12; i++) SettingsRow(title: '行$i')
              ]),
            ),
          ],
        ));
    // 参考图的状态栏高 20，这里没有
    expect(tester.getRect(find.byKey(const ValueKey('头像'))),
        const Rect.fromLTWH(137.5, 22, 100, 100));
    Rect action(String s) => tester.getRect(find
        .ancestor(of: find.text(s), matching: find.byType(InkWell))
        .first);
    expect(action('一').top, 220);
    expect(action('一').size, const Size(79.75, 58));
    expect(action('二').left - action('一').right, 8);
    expect(tester.getRect(find.widgetWithText(SettingsRow, '行0')).top, 310);

    double opacity() => tester
        .widget<AnimatedOpacity>(find.ancestor(
            of: find.text('小雨'), matching: find.byType(AnimatedOpacity)))
        .opacity;
    expect(opacity(), 0);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -260));
    await tester.pumpAndSettle();
    expect(opacity(), 1);
  });
}
