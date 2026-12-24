// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import 'tg_mac_metrics.dart';

/// 聊天页、资料页、设置页照 Telegram iOS 版（iPhone SE 3，375×667 点）实拍图逐像素量出的
/// 尺寸，单位是点。按钮、卡片、成员行等通用的在 tg_metrics.dart。
abstract final class TgChat {
  static bool get _mac => DesktopLayout.enabled;

  // ===== 悬浮顶栏 =====

  /// 返回胶囊：箭头中心离左边 [backArrowCenter]，后面跟未读圆标。没有未读时是正圆。
  static const double backBadge = 18;
  static const double backBadgeText = 13;
  static const double backArrowCenter = 20;
  static const double backBadgeRight = 11;

  /// 标题胶囊的最小宽度、左右内边距，离两侧按钮的距离。
  static const double titleMinWidth = 178;
  static const double titlePadding = 19;
  static const double titleGap = 16;
  static const double titleSubtitleSize = 12;

  /// 右侧头像直径，外面留一圈玻璃底凑成按钮大小。
  static const double headerAvatar = 38;

  /// 顶栏下面的置顶条、密钥横幅离顶栏、左右边的距离。
  static const double barGap = 6;
  static const double barSide = 10;

  // ===== 气泡 =====

  static double get bubbleRadius => _mac ? TgMac.bubbleRadius : 17;

  /// 同一个人连发时，挨着的两个气泡在头像那一侧的圆角。
  static double get bubbleJoinedRadius => _mac ? TgMac.bubbleRadius : 8;

  /// 尾巴伸出气泡的宽度。
  static const double tail = 5;

  /// 气泡离屏幕边的距离；群里别人的气泡让开头像。
  static double get bubbleSide => _mac ? TgMac.bubbleSide : 10;
  static double get groupBubbleLeft => _mac ? TgMac.groupBubbleLeft : 48;
  static const double groupAvatar = 34;
  static double get groupAvatarLeft => _mac ? TgMac.groupAvatarLeft : 7;

  /// 气泡到另一侧屏幕边至少留多少：私聊、自己发的 80，群里别人的 61。
  static const double bubbleOpposite = 80;
  static const double groupBubbleOpposite = 61;

  /// 连发的气泡之间、换人之后的间距。
  static double get bubbleJoinedGap => _mac ? TgMac.bubbleJoinedGap : 2;
  static const double bubbleGap = 8;

  static double get bubblePaddingX => _mac ? TgMac.bubblePaddingX : 10;
  static double get bubblePaddingY => _mac ? TgMac.bubblePaddingY : 5.5;
  static const double messageSize = 17;

  /// 17 号字的行高 22.67。
  static double get messageHeight => _mac ? TgMac.messageLine / TgMac.message : 4 / 3;
  static const double senderSize = 14;
  static const double senderLine = 18.5;
  static const double timeSize = 11;

  /// 正文到时间的距离；时间右端离气泡边，发出的后面有勾，离得近些。
  static const double timeGap = 7.5;
  static const double timeRight = 12;
  static const double checkRight = 8;

  /// 图片外面一圈气泡底色。
  static const double imageBorder = 1;

  /// 图片上时间胶囊的高度、离图片边的距离。
  static const double overlayHeight = 18;
  static const double overlayInset = 6;

  // ===== 日期胶囊 =====

  static const double dateHeight = 22;
  static const double datePadding = 6.5;
  static const double dateTextSize = 13;
  static const double dateGap = 9;

  // ===== 输入栏 =====

  /// 按钮直径、输入框一行时的高度。
  static const double input = 40;

  /// 离屏幕左右和底边。
  static const double inputSide = 8;

  /// 按钮和输入框之间。
  static double get inputGap => _mac ? TgMac.chatGap : 6;

  /// 最后一条消息到输入栏。
  static const double inputTop = 14;
  static const double inputPadding = 13;
  static const double inputTextSize = 17;

  // ===== 资料页 =====

  static double get infoAvatar => _mac ? TgMac.infoAvatar : 100;

  /// 头像顶边离状态栏底边，和顶栏按钮部分重叠。
  static double get infoAvatarTop => _mac ? TgMac.infoAvatarTop : 22;
  static double get infoNameSize => _mac ? TgMac.infoName : 28;

  /// 名字、副标题的行高，合起来是头像底边到 [infoHeaderBottom] 之前的那一段。
  static double get infoNameTop => _mac ? 18 : 8;
  static double get infoNameLine => _mac ? 24 : 34;
  static double get infoSubtitleSize => _mac ? TgMac.infoSubtitle : 17;
  static double get infoSubtitleLine => _mac ? 26 : 22;

  /// 副标题底边到操作按钮、到第一张卡片（没有按钮时）。
  static double get infoActionsTop => _mac ? 13 : 34;
  static double get infoCardTop => _mac ? 22 : 45;

  /// 一排操作按钮。宽度平分，间距 [actionGap]。
  static const double actionHeight = 58;
  static const double actionRadius = 16;
  static const double actionGap = 8;
  static const double actionIcon = 24;
  static const double actionLabelSize = 11;

  /// 操作按钮到下面的卡片。
  static double get actionsBottom => _mac ? 22 : 32;

  /// 资料行：上面标签、下面内容，分隔线左右都缩进 16。
  static double get infoRow => _mac ? 57 : 69;
  static double get infoLabelSize => _mac ? 12 : 14;

  /// 群成员卡片第一行的邀请。
  static const double inviteRow = 44;

  /// 身份标签。
  static const double tagHeight = 20;
  static const double tagPadding = 6;
  static const double tagTextSize = 13;

  // ===== 设置页 =====

  static double get settingsIcon => _mac ? TgMac.icon : 30;
  static double get settingsIconRadius => _mac ? TgMac.iconRadius : 8;
  static double get settingsIconGap => _mac ? TgMac.iconGap : 15;

  /// 带图标的行分隔线起点，右边也缩进 16。
  static double get settingsDivider => _mac ? TgMac.cardPadding + TgMac.icon + TgMac.iconGap : 60;
  static const double settingsText = 17;
  static double get settingsSubtitle => _mac ? 12 : 15;
  static double get settingsNote => _mac ? TgMac.note : 13;

  /// 组标题、说明的行高，和卡片的距离。
  static double get settingsNoteLine => _mac ? 15 : 16;
  static double get settingsNoteGap => _mac ? 4.5 : 6.5;

  /// 子页面的组间距；上一组有说明时加大。主页用 [Tg.cardGap]。
  static double get settingsGap => _mac ? 20 : 35;
  static double get settingsNoteBottom => _mac ? 20 : 42;

  /// 顶栏按钮底边到子页面第一张卡片。
  static double get settingsTop => _mac ? 26 : 30;

  // ===== 电脑 =====

  static double get message => _mac ? TgMac.message : messageSize;
  static double get settingsTitle => _mac ? TgMac.text : settingsText;
}

/// 从同一组图量出的颜色，夜间没有实拍，按 Telegram 夜间模式推。
@immutable
class TgChatColors {
  const TgChatColors._({
    required this.datePill,
    required this.bubbleEdge,
    required this.admin,
    required this.owner,
    required this.warningPill,
    required this.glassSecondary,
    required this.glassAccent,
    required this.glassError,
    required this.glassVerified,
    required this.glassWarning,
  });

  /// 日期胶囊、系统提示，白字。
  final Color datePill;

  /// 气泡外沿的细线。
  final Color bubbleEdge;

  /// 管理员、群主标签的文字，底色是它的 10%。
  final Color admin;
  final Color owner;

  /// 气泡下面的警告标注，白字。
  final Color warningPill;

  /// 玻璃底上的次要文字、主色文字、警告。底下透出聊天背景，比白底上的深一档才看得清。
  final Color glassSecondary;
  final Color glassAccent;
  final Color glassError;

  /// 名字旁的加密状态：已验证、有风险。
  final Color glassVerified;
  final Color glassWarning;

  static const _light = TgChatColors._(
    datePill: Color(0xD940684D),
    bubbleEdge: Color(0x1F000000),
    admin: Color(0xFF48A354),
    owner: Color(0xFF956AC8),
    warningPill: Color(0xF0B3261E),
    glassSecondary: Color(0xFF5F6468),
    glassAccent: Color(0xFF0062BD),
    glassError: Color(0xFFB71C1C),
    glassVerified: Color(0xFF1E8E3E),
    glassWarning: Color(0xFFC75B00),
  );

  static const _dark = TgChatColors._(
    datePill: Color(0xCC2C2C2E),
    bubbleEdge: Color(0x00000000),
    admin: Color(0xFF6CC479),
    owner: Color(0xFFB794E4),
    warningPill: Color(0xF0B3261E),
    glassSecondary: Color(0xFF8D8E93),
    glassAccent: Color(0xFF5E9CF8),
    glassError: Color(0xFFFF6961),
    glassVerified: Color(0xFF6CC479),
    glassWarning: Color(0xFFFFB74D),
  );

  static TgChatColors of(BuildContext context) => forTheme(Theme.of(context));

  static TgChatColors forTheme(ThemeData theme) =>
      theme.brightness == Brightness.dark ? _dark : _light;
}
