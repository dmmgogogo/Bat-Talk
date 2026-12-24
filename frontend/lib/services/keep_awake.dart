// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:wakelock_plus/wakelock_plus.dart';

import '../utils/debug_log_buffer.dart';

/// 屏幕常亮（docs/calls-video-desktop-plan.md 6.2）：摄像头开着或在看对方画面时打开，
/// 结束后必须关掉。
class KeepAwake {
  KeepAwake._();

  /// 重复设置同一个值没有副作用。失败只记日志，不影响通话。
  static Future<void> set(bool on) async {
    try {
      await WakelockPlus.toggle(enable: on);
    } catch (e) {
      DebugLogBuffer.instance.add('[KeepAwake] set($on) 失败: $e');
    }
  }
}
