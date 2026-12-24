// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/providers/auth_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

/// 同一个进程里退出、换另一个账号登录：上一个账号的状态不能留下来。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late ProviderContainer container;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('account_switch_');
    Hive.init(dir.path);
    await Hive.openBox(AppConfig.userBox);
    container = ProviderContainer();
  });

  tearDown(() async {
    container.dispose();
    await Hive.close();
    await dir.delete(recursive: true);
  });

  test('换账号后，自己的用户 id 是新账号的', () async {
    final box = Hive.box(AppConfig.userBox);
    await box.put('user_id', 1);
    final page = container.listen(userIdProvider, (_, __) {});
    expect(page.read(), 1);

    page.close(); // 退出登录，用到它的页面都关了
    await container.pump();
    await box.put('user_id', 2);

    expect(container.listen(userIdProvider, (_, __) {}).read(), 2);
  });

  test('换账号后，上一个账号的群未读不计入', () async {
    final home = container.listen(groupUnreadProvider, (_, __) {});
    container.read(groupUnreadProvider.notifier).increment(7, messageId: 1);
    await container.pump();
    expect(home.read(), {7: 1});

    home.close();
    await container.pump();

    expect(container.read(groupUnreadProvider), isEmpty);
  });
}
