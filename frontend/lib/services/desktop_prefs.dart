// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';

import '../config/app_config.dart';
import '../utils/debug_log_buffer.dart';

/// Mac「设置 → 通用」里存在本机的开关。和外观、语言放在一起，退出登录不清除。
enum DesktopPref {
  /// 新消息通知。不管来电。
  notifications('desktop_notifications', true),

  /// 收到消息的提示音。
  sound('desktop_message_sound', true),

  /// 程序坞图标上的未读数。
  dockBadge('desktop_dock_badge', true),

  /// 按 ⌘+Return 发送、Return 换行。关着时 Return 发送、Shift+Return 换行。
  commandReturn('desktop_send_command_return', false);

  const DesktopPref(this.key, this.fallback);

  final String key;
  final bool fallback;

  /// 直接从本机读，供界面以外的代码使用。读不到或值不认识时是默认值。
  bool get isOn {
    if (!Hive.isBoxOpen(AppConfig.settingsBox)) return fallback;
    final saved = Hive.box(AppConfig.settingsBox).get(key);
    return saved is bool ? saved : fallback;
  }
}

class DesktopPrefsNotifier extends StateNotifier<Map<DesktopPref, bool>> {
  DesktopPrefsNotifier() : super(_read());

  static Map<DesktopPref, bool> _read() =>
      {for (final pref in DesktopPref.values) pref: pref.isOn};

  Future<void> set(DesktopPref pref, bool on) async {
    try {
      final saving = Hive.box(AppConfig.settingsBox).put(pref.key, on);
      state = {...state, pref: on};
      await saving;
    } catch (e) {
      DebugLogBuffer.instance.add('[DesktopPrefs] 保存失败: $e');
      // 没存上就显示实际生效的值
      if (mounted) state = _read();
    }
  }
}

final desktopPrefsProvider =
    StateNotifierProvider<DesktopPrefsNotifier, Map<DesktopPref, bool>>(
        (ref) => DesktopPrefsNotifier());
