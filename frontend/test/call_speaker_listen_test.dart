// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:bat_talk/services/call_media.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 单独一个文件：插件的监听整个进程只开始一次，别的测试先取过 mediaDevices 就看不出顺序。
void main() {
  test('第一次用到 WebRTC 就是切外放：先监听事件通道，再切换', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    for (final name in ['FlutterWebRTC.Event', 'FlutterWebRTC.Method']) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
        calls.add(call.method);
        return null;
      });
    }
    await const CallMediaPlatform().setSpeakerphoneOn(false);
    expect(calls, containsAllInOrder(['listen', 'enableSpeakerphone']));
  });
}
