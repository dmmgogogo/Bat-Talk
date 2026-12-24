// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:io';

import 'package:bat_talk/services/websocket_service.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// 所有测试运行前先执行：WebSocket 只能连本机。
///
/// 普通 HTTP 请求测试框架自己会拦（一律返回 400），WebSocket 不走 HttpOverrides，
/// 不拦就会真的连到线上。
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  WebSocketService.defaultChannelFactory = (uri) {
    if (!const {'localhost', '127.0.0.1', '::1'}.contains(uri.host)) {
      throw SocketException('测试不许连外网：${uri.host}');
    }
    return WebSocketChannel.connect(uri);
  };
  await testMain();
}
