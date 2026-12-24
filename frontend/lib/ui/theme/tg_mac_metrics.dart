// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

/// 照 Mac 版 Telegram（窗口 1298×779 点）实测的尺寸，单位是点。只在电脑上用，
/// 手机的在 tg_metrics.dart、tg_chat_metrics.dart。
abstract final class TgMac {
  // ===== 窗口 =====

  /// 中栏离窗口边的距离。
  static const double gap = 8;
  static const double paneRadius = 16;

  /// 最左边一栏的顶上给红绿灯让出的高度。
  static const double titleInset = 32;

  /// 整窗页面左上角的按钮要让到红绿灯右边。
  static const double trafficLights = 84;

  // ===== 中栏 =====

  static const double master = 316;

  /// 内容离卡片左右边。
  static const double side = 10;
  static const double header = 30;
  static const double headerPadding = 10;
  static const double headerSide = 14;
  static const double titleSize = 13.5;
  static const double search = 30;
  static const double searchText = 13;

  /// 归档条占的高度，框离卡片边 [archiveInset]。
  static const double archive = 35;
  static const double archiveInset = 5;

  static const double chatRow = 70;
  static const double chatLine = 18;
  static const double chatAvatar = 50;

  /// 选中行的底色离行边、圆角。
  static const double selectedInset = 3;
  static const double selectedRadius = 12;

  /// 左栏选中行的底色，浅色皮肤比主色浅一档。
  static Color selectedRow(ThemeData theme) =>
      theme.brightness == Brightness.dark
          ? theme.colorScheme.primary
          : const Color(0xFF4C90C7);

  static const double personRow = 50;
  static const double callRow = 46;
  static const double personAvatar = 36;
  static const double personName = 13;
  static const double personSubtitle = 12;

  // ===== 底部标签条 =====

  static const double tabBar = 48;
  static const double tabSide = 20;
  static const double tabBottom = 16;
  static const double tabInset = 4;
  static const double tabIcon = 26;
  static const double tabAvatar = 30;

  /// 列表底部给标签条留的空白。
  static const double listBottom = tabBar + tabBottom * 2;

  // ===== 聊天 =====

  /// 悬浮的胶囊、按钮离右栏边。
  static const double chatInset = 12;
  static const double chatButton = 40;
  static const double chatGap = 10;
  static const double headerAvatar = 32;
  static const double headerPill = 218;

  static const double message = 13;
  static const double messageLine = 16;
  static const double bubblePaddingX = 11;
  static const double bubblePaddingY = 8;
  static const double bubbleRadius = 16;
  static const double bubbleSide = 19;
  static const double bubbleJoinedGap = 4;
  static const double groupBubbleLeft = 57;
  static const double groupAvatarLeft = 16;

  // ===== 设置、资料 =====

  static const double contentWidth = 600;
  static const double cardRadius = 16;
  static const double cardPadding = 14;
  static const double row = 41;
  static const double text = 13;

  /// 对话框标题，正文和按钮文字用 [text]。
  static const double dialogTitle = 15;

  /// 整宽按钮、表单输入框的高度；对话框里的按钮用 [control]。
  static const double formRow = 36;
  static const double control = 32;
  static const double note = 11.5;
  static const double icon = 24;
  static const double iconRadius = 6;
  static const double iconGap = 10;
  static const double switchHeight = 21;

  /// 左栏里选中胶囊离卡片边。
  static const double settingsSide = 12;

  static const double infoWidth = 674;
  static const double infoAvatar = 120;
  static const double infoAvatarTop = 22;
  static const double infoName = 16;
  static const double infoSubtitle = 12.5;
  static const double infoAction = 56;
  static const double infoActionSpacing = 75;
}
