// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart';

/// 是否使用桌面界面，全应用只认这一个判断。
class DesktopLayout {
  DesktopLayout._();

  /// 测试里设为 true / false 强制走桌面 / 手机分支，用完必须还原成 null。
  @visibleForTesting
  static bool? debugOverride;

  /// 用 defaultTargetPlatform 而不是 Platform.isMacOS：真机上两者相同，但
  /// `flutter test` 跑在 Mac 上时后者为 true，手机测试会全部走进桌面分支。
  static bool get enabled =>
      debugOverride ??
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS);
}

/// 各平台能用哪些功能。界面入口和服务层都按这里的取值决定显示、初始化与否，
/// 不要在别处直接判断平台。
class DesktopCaps {
  DesktopCaps._();

  static bool get isDesktop => DesktopLayout.enabled;

  /// 语音和视频通话：为 false 时不初始化通话服务、不显示入口、连接参数带 call=0。
  static bool get calls => true;

  /// 拍照入口。摄像头扫码不看这一项。
  static bool get camera => !isDesktop;

  /// 用摄像头扫码（授权新设备）。桌面先放开，与拍照入口分开控制。
  static bool get scan => true;

  /// 扫旧手机的迁移码，把密钥迁进来。电脑只支持显示二维码让手机扫。
  static bool get migrationImport => !isDesktop;

  /// 应用内购买（赞助）。
  static bool get iap => !isDesktop;

  /// 系统分享面板。
  static bool get shareSheet => !isDesktop;

  /// 远程推送（APNs / FCM）和推送登记。
  static bool get remotePush => !isDesktop;

  /// 录语音消息。桌面先放开，D1b 实测录音不可用时改成 !isDesktop。
  static bool get voiceRecord => true;

  /// 重置身份只能在手机上操作。
  static bool get resetIdentity => !isDesktop;
}
