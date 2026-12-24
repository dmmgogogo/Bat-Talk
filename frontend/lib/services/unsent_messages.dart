// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';

import 'e2ee/message_codec_v3.dart' show newMessageId;

String _hex(Uint8List bytes) =>
    [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

/// 不会重发的消息（附件）用的 client_msg_id。
String newClientMsgId() => _hex(newMessageId());

/// 一条正在发送或发送失败的文字、贴纸。
class OutgoingMessage {
  OutgoingMessage(
      {required this.userId,
      required this.plaintext,
      required this.type,
      Uint8List? mid})
      : _mid = mid ?? newMessageId();

  /// 发送的账号
  final int userId;
  final String plaintext;
  final int type;

  Uint8List _mid;

  /// v3 用它做 mid，同时作为 client_msg_id 让服务端去重，重发时不变。
  Uint8List get mid => _mid;

  String get clientId => _hex(_mid);

  /// 本机同步到了这一条：没收到响应，但其实发成功了。
  bool get delivered => _delivered;
  bool _delivered = false;

  /// 收起失败提示、从输入框里去掉。
  void Function()? closeNotice;
  void Function()? removeFromInput;

  /// 当成新消息：原来那条可能已经删除或撤回，沿用 id 会被当成重发。
  void renew() => _mid = newMessageId();
}

/// 没有确认结果的消息，只在内存里，退出登录时清空。
class UnsentMessages {
  UnsentMessages._();

  static final _all = <OutgoingMessage>{};

  static void track(OutgoingMessage message) => _all.add(message);
  static void forget(OutgoingMessage message) => _all.remove(message);

  /// 从服务器同步到 [userId] 自己发的一条消息。服务端把 client_msg_id 放在 message_key 末尾。
  static void onReceived(int userId, {required String messageKey, String? mid}) {
    for (final m in _all.toList()) {
      if (m.userId != userId ||
          !(messageKey.endsWith('-c-${m.clientId}') ||
              mid == base64Encode(m.mid))) {
        continue;
      }
      _all.remove(m);
      m._delivered = true;
      m.closeNotice?.call();
      m.removeFromInput?.call();
    }
  }

  /// 有消息被删除或撤回，事件里认不出是不是这几条：之后再发都当成新消息。
  static void onDeleted(int userId) {
    for (final m in _all) {
      if (m.userId == userId) m.renew();
    }
  }

  /// 退出登录时要一起清掉东西的，在这里登记。
  static final onClear = <void Function()>{};

  static void clear() {
    for (final action in onClear.toList()) {
      action();
    }
    for (final m in _all.toList()) {
      m.closeNotice?.call();
    }
    _all.clear();
  }
}
