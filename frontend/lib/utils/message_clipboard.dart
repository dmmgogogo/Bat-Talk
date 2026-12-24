// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

/// 复制消息内容都走这里：桌面登出清除时，剪贴板里还是这段内容就一起清掉。
/// 只在内存里记摘要，不记原文；应用重启之后就认不出来了。
class MessageClipboard {
  MessageClipboard._();

  static Digest? _copied;

  static Future<void> copy(String text) {
    _copied = sha256.convert(utf8.encode(text));
    return Clipboard.setData(ClipboardData(text: text));
  }

  /// 用户后来复制了别的就不动。
  static Future<void> clearIfOurs() async {
    final copied = _copied;
    if (copied == null) return;
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text != null && sha256.convert(utf8.encode(text)) == copied) {
      await Clipboard.setData(const ClipboardData(text: ''));
    }
    _copied = null;
  }
}
