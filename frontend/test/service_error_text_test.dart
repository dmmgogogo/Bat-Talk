// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

/// 测试框架的假网络对任何请求都回 400 加空正文，正好相当于网关出错、正文不是 JSON。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('service_error')).path);
    for (final name in [AppConfig.userBox, AppConfig.settingsBox]) {
      await Hive.openBox(name, bytes: Uint8List(0));
    }
  });
  tearDownAll(Hive.close);

  test('正文不是 JSON 时提示请求失败，不把程序错误显示给用户', () async {
    final message = throwsA(isA<Exception>()
        .having((e) => e.toString(), '文字', 'Exception: 请求失败'));
    await expectLater(FriendService().getFriendList(), message);
    await expectLater(GroupService().getUserGroups(), message);
  });
}
