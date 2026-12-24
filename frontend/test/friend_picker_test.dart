// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 选人组件：首字母分组、字母索引、键盘回车选人。
import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/tg/friend_picker.dart';
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:bat_talk/utils/name_index.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

Friend _friend(int id, String name) => Friend(
      userId: id,
      username: 'u$id',
      nickname: name,
      status: FriendStatus.accepted,
      isInitiator: false,
      createdAt: DateTime(2026),
    );

void main() {
  test('分组字母：拉丁字母、常用汉字、姓氏多音字、其余归 #', () {
    const cases = {
      'alice': 'A', 'Bob': 'B', ' carol': 'C', '张三': 'Z', '李雷': 'L',
      '王强': 'W', '陈默': 'C', '欧阳': 'O', '曾小雨': 'Z', '单雄信': 'S',
      '解晓东': 'X', '仇英': 'Q', '一': 'Y', '龥': 'Y',
      '123': '#', '🍎果园': '#', '': '#', 'Émile': '#',
    };
    cases.forEach((name, letter) =>
        expect(nameIndexLetter(name), letter, reason: name));
  });

  group('选人', () {
    setUp(() async {
      mockPlugins();
      for (final box in [
        AppConfig.settingsBox,
        AppConfig.userBox,
        AppConfig.keysBox,
      ]) {
        await openMemoryBox(box);
      }
    });
    tearDown(Hive.close);

    testWidgets('按字母分组，点索引跳过去；回车选中搜到的第一个，已在群里的不能选', (tester) async {
      tester.view.physicalSize = const Size(375, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final selected = <int>{};
      final friends = [
        _friend(1, '张三'),
        for (var i = 0; i < 14; i++) _friend(10 + i, 'Bob$i'),
        _friend(2, 'alice'),
        _friend(3, '9527'),
      ];
      await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
          theme: AppSkin.classicBlueTheme(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) => FriendPicker(
                friends: friends,
                selected: selected,
                memberIds: const {10},
                onToggle: (id) => setState(() =>
                    selected.contains(id) ? selected.remove(id) : selected.add(id)),
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final names = [
        for (final row in tester.widgetList<TgPersonRow>(find.byType(TgPersonRow)))
          row.name
      ];
      expect(names.take(3), ['alice', 'Bob0', 'Bob1']);
      expect(find.text('张三').hitTestable(), findsNothing);

      // 索引里的 Z 在最右边
      final z = find.text('Z').evaluate().map((e) => find.byWidget(e.widget));
      await tester.tapAt(tester.getCenter(z.last));
      await tester.pumpAndSettle();
      expect(find.text('张三').hitTestable(), findsOneWidget);
      expect(find.text('9527').hitTestable(), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'bob');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(selected, {11}, reason: 'Bob0 已经在群里');
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '');
      await tester.tap(find.byKey(const ValueKey('selected_11')));
      await tester.pumpAndSettle();
      expect(selected, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 70));
    });
  });
}
