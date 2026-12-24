// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import 'tg_mac_metrics.dart';

/// 照 Telegram iOS 版（iPhone SE 3，375×667 点）实拍图逐像素量出的尺寸，单位是点。
/// 界面里要用这些数的地方都从这里取，不再各写各的。
abstract final class Tg {
  // ===== 通用 =====

  /// 内容、按钮、胶囊条离屏幕左右边的距离。
  static const double side = 16;

  /// 分隔线粗细（2 倍屏上一个像素）。
  static const double hairline = 0.5;

  // ===== 顶栏 =====

  /// 圆形按钮直径，也是文字胶囊按钮的高度。
  static const double button = 44;

  /// 右上角两个圆形按钮之间的距离。
  static const double headerButtonGap = 12;

  /// 按钮离状态栏底边的距离。
  static const double headerTop = 10;

  /// 按钮下面到筛选条或搜索框的距离。
  static const double headerBottom = 10;

  /// 标题和按钮文字的字号。标题 w600，按钮 w500。
  static const double titleSize = 17;

  /// 标题下面那行小字（已选/上限）。
  static const double headerSubtitleSize = 13;

  /// 文字胶囊按钮左右的内边距。
  static const double pillPadding = 13;

  // ===== 筛选条 =====

  /// 整条胶囊的高度，圆角是一半。
  static const double segmentHeight = 40;

  /// 选中块离胶囊边的距离，选中块高 34。
  static const double segmentInset = 3;

  /// 每一格文字左右的留白。
  static const double segmentPadding = 16;
  static const double segmentTextSize = 15;

  // ===== 聊天列表 =====

  /// 一行的高度，三行文字各 [chatLine] 高，上下各留 [chatPadding]。
  static const double chatRow = 76;
  static const double chatPadding = 8;
  static const double chatLine = 20;
  static const double chatAvatar = 60;

  /// 头像到文字。
  static const double avatarGap = 10;
  static const double chatNameSize = 16;
  static const double chatPreviewSize = 15;
  static const double chatTimeSize = 14;

  /// 未读圆标：一位数是直径 20 的正圆。
  static const double badge = 20;
  static const double badgeTextSize = 14;

  /// 置顶图标，右边比圆标再缩进 [pinInset]。
  static const double pin = 19;
  static const double pinInset = 1;

  // ===== 底部导航 =====

  static const double navHeight = 62;

  /// 离屏幕左右两边、底边的距离。
  static const double navSide = 21;
  static const double navBottom = 21;

  /// 选中块离外框的距离。选中块比一格宽 [navSelectedExtra]。
  static const double navInset = 4;
  static const double navSelectedExtra = 17;
  static const double navIcon = 27;

  /// 底栏里自己的头像。比图标小，选中时外面那圈才不碰到下面的字。
  static const double navAvatar = 24;
  static const double navAvatarRing = 1.5;
  static const double navLabelSize = 10;

  // ===== 弹出的整页卡片 =====

  /// 卡片顶边比状态栏底边低多少，露出后面那一页。
  static const double sheetGap = 10;

  /// 卡片顶部圆角。
  static const double sheetRadius = 38;

  /// 卡片里按钮离卡片顶边的距离。
  static const double sheetHeaderTop = 18;

  /// 灰底的表单卡片（新联系人）高一点。
  static const double sheetFormHeaderTop = 15.5;

  /// 卡片后面那一页左右各缩进多少。
  static const double sheetBehindInset = 16;

  // ===== 搜索框、输入框 =====

  static const double field = 44;

  /// 搜索框到列表第一行。
  static const double searchBottom = 13;
  static const double fieldTextSize = 17;

  /// 选人页输入框的字号。
  static const double tokenTextSize = 15;

  // ===== 联系人列表 =====

  static const double personRow = 53;
  static const double personAvatar = 40;

  /// 头像左边距，比 [side] 少 1。
  static const double personSide = 15;
  static const double personNameSize = 17;
  static const double personSubtitleSize = 13;

  /// 名字的起点。
  static const double personText = personSide + personAvatar + avatarGap;

  /// 「新建群组」这类操作行，图标中心离左边 [actionIconCenter]。
  static const double actionRow = 54;
  static const double actionIconCenter = 34.5;

  /// 选人时行首的圆圈。
  static const double check = 22;
  static const double checkSide = 17;

  /// 有圆圈时头像、名字的起点。
  static const double checkedAvatar = 53;
  static const double checkedText = checkedAvatar + personAvatar + avatarGap;

  /// 字母分组标题。
  static const double sectionHeader = 29;
  static const double sectionTextSize = 13;

  /// 右侧字母索引，每个字母占的高度。
  static const double indexLetter = 15;
  static const double indexTextSize = 11;

  // ===== 分组卡片 =====

  static double get cardRadius => _mac ? TgMac.cardRadius : 26;
  static double get cardRow => _mac ? TgMac.row : 52;
  static double get cardPadding => _mac ? TgMac.cardPadding : 16;
  static const double cardGap = 24;

  // ===== 开关 =====

  static const Size switchSize = Size(63, 28);
  static const Size switchKnob = Size(38, 24);
  static const double switchInset = 2;

  // ===== 电脑 =====
  // 按 Mac 版 Telegram 实测，见 tg_mac_metrics.dart。对话框里的按钮、胶囊条仍按比例收紧。

  static bool get _mac => DesktopLayout.enabled;
  static double get buttonSize => _mac ? 32 : button;
  static double get segmentSize => _mac ? 32 : segmentHeight;
  static double get segmentText => _mac ? 13 : segmentTextSize;
  static double get searchHeight => _mac ? TgMac.search : field;
  static double get searchText => _mac ? TgMac.searchText : fieldTextSize;
  static double get chatRowHeight => _mac ? TgMac.chatRow : chatRow;
  static double get chatLineHeight => _mac ? TgMac.chatLine : chatLine;
  static double get chatAvatarSize => _mac ? TgMac.chatAvatar : chatAvatar;
  static double get chatName => _mac ? 14 : chatNameSize;
  static double get chatPreview => _mac ? 13 : chatPreviewSize;
  static double get chatTime => _mac ? 12 : chatTimeSize;
  static double get personName => _mac ? TgMac.personName : personNameSize;
  static double get personSubtitle =>
      _mac ? TgMac.personSubtitle : personSubtitleSize;
  static double get personRowHeight => _mac ? TgMac.personRow : personRow;
  static double get personAvatarSize =>
      _mac ? TgMac.personAvatar : personAvatar;

  /// 列表行的左右边距，联系人行的左边距。
  static double get listSide => _mac ? TgMac.side : side;
  static double get personLeft => _mac ? TgMac.side : personSide;
  static double get personTextStart =>
      personLeft + personAvatarSize + avatarGap;
  static double get checkedTextStart =>
      checkedAvatar + personAvatarSize + avatarGap;

  /// 列表底部给悬浮的底栏留的空白。
  static double get listBottom =>
      _mac ? TgMac.listBottom : navHeight + navBottom + 24;

  /// 居中对话框的尺寸，窗口小时跟着缩。
  static const Size dialog = Size(420, 620);

  /// 只有几个输入框的小卡片的宽度，照 Mac 版 Telegram 的「添加联系人」。
  static const double compactDialog = 320;
  static const double dialogRadius = 16;

  /// 放大系统字号时，固定高度的行跟着变高。
  static double scaled(BuildContext context, double height) {
    final factor = MediaQuery.textScalerOf(context).scale(16) / 16;
    return factor > 1 ? height * factor : height;
  }
}

/// 从同一组图量出的颜色，夜间按 Telegram 夜间模式推。主色、文字色跟皮肤走。
@immutable
class TgColors {
  const TgColors._({
    required this.pinned,
    required this.separator,
    required this.secondary,
    required this.placeholder,
    required this.mark,
    required this.field,
    required this.glass,
    required this.glassBorder,
    required this.selected,
    required this.grouped,
    required this.card,
    required this.sheet,
    required this.disabled,
    required this.switchOn,
    required this.switchOff,
  });

  /// 置顶区。
  final Color pinned;
  final Color separator;

  /// 时间、预览、在线状态。
  final Color secondary;
  final Color placeholder;

  /// 图钉、静音图标、免打扰的圆标。
  final Color mark;

  /// 搜索框。
  final Color field;

  /// 按钮、胶囊条、底栏的底色和描边。
  final Color glass;
  final Color glassBorder;

  /// 胶囊条和底栏里的选中块。
  final Color selected;

  /// 分组卡片页的底色和卡片。
  final Color grouped;
  final Color card;

  /// 弹出的整页卡片。
  final Color sheet;

  /// 不能点的圆形按钮。
  final Color disabled;

  /// 开关打开、关闭时的底色。
  final Color switchOn;
  final Color switchOff;

  static const _light = TgColors._(
    pinned: Color(0xFFF7F7F7),
    separator: Color(0xFFC7C7CB),
    secondary: Color(0xFF8E8E92),
    placeholder: Color(0xFFC5C5CA),
    mark: Color(0xFFB6B6BB),
    field: Color(0xFFEFEFEF),
    glass: Color(0xFFFCFCFC),
    glassBorder: Color(0x1F000000),
    selected: Color(0xFFE8E8E9),
    grouped: Color(0xFFEFEFF3),
    card: Color(0xFFFFFFFF),
    sheet: Color(0xFFFFFFFF),
    disabled: Color(0xFFC9C9CC),
    switchOn: Color(0xFF34C759),
    switchOff: Color(0xFFE4E4E7),
  );

  static const _dark = TgColors._(
    pinned: Color(0xFF1C1C1D),
    separator: Color(0xFF434346),
    secondary: Color(0xFF8D8E93),
    placeholder: Color(0xFF636366),
    mark: Color(0xFF636366),
    field: Color(0xFF2C2C2E),
    glass: Color(0xFF242426),
    glassBorder: Color(0x24FFFFFF),
    selected: Color(0xFF3A3A3C),
    grouped: Color(0xFF1C1C1D),
    card: Color(0xFF2C2C2E),
    sheet: Color(0xFF1C1C1D),
    disabled: Color(0xFF3A3A3C),
    switchOn: Color(0xFF30D158),
    switchOff: Color(0xFF48484B),
  );

  static TgColors of(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark ? _dark : _light;
}
