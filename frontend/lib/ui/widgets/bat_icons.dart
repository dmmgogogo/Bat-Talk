// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/widgets.dart';

/// 自己画的图标，字体由 tool/make_icons.py 生成。
abstract final class BatIcons {
  /// 两个圆气泡，底栏「聊天」用。
  static const IconData chats = IconData(0xE000, fontFamily: 'BatIcons');

  /// 一个圆气泡，空状态用。
  static const IconData chat = IconData(0xE001, fontFamily: 'BatIcons');
}
