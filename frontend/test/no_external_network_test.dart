// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('测试里连线上会直接报错，重置后也一样', () {
    final uri = Uri.parse(AppConfig.wsUrl);
    final ws = WebSocketService();
    expect(() => ws.channelFactory(uri), throwsA(isA<SocketException>()));
    ws.resetForTest();
    expect(() => ws.channelFactory(uri), throwsA(isA<SocketException>()));
  });
}
