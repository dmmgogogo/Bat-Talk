// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 屏幕常亮（docs/calls-video-desktop-plan.md 6.2）：开关原样传给插件，插件出错不影响通话。
import 'package:bat_talk/services/keep_awake.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _pigeon =
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle';
const _mac = MethodChannel('wakelock_plus_macos');

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  tearDown(() {
    messenger.setMockMessageHandler(_pigeon, null);
    messenger.setMockMethodCallHandler(_mac, null);
  });

  // 测试进程里用哪条通道取决于插件有没有按 macOS 注册，两条都接上
  test('打开和关闭各传一次', () async {
    final sent = <Object?>[];
    messenger.setMockMessageHandler(_pigeon, (data) async {
      sent.add(data!.buffer.asUint8List().toList());
      return const StandardMessageCodec().encodeMessage(<Object?>[null]);
    });
    messenger.setMockMethodCallHandler(_mac, (call) async {
      sent.add('${call.arguments}');
      return true;
    });
    await KeepAwake.set(true);
    await KeepAwake.set(false);
    expect(sent, hasLength(2));
    expect(sent[0], isNot(sent[1]));
  });

  test('插件不可用时不抛异常', () async {
    await KeepAwake.set(true);
    await KeepAwake.set(false);
  });
}
