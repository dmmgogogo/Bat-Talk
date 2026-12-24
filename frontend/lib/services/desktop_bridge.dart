// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../platform/desktop_caps.dart';
import '../utils/debug_log_buffer.dart';

/// 剪贴板里的文件和图片。两样都没有时按文字粘贴。
class DesktopClipboard {
  const DesktopClipboard({this.files = const [], this.imagePng});

  /// 文件的本机路径。
  final List<String> files;

  /// 图片，PNG 编码。
  final Uint8List? imagePng;

  bool get isEmpty => files.isEmpty && imagePng == null;
}

/// Mac 上一次升级走到哪一步，由 SparkleUpdater.swift 发来，名字两边一致。
enum DesktopUpdatePhase {
  checking,
  downloading,
  extracting,

  /// 验过签名，等用户点「安装并重新打开」。
  ready,
  installing,

  /// Sparkle 那边没有可装的版本。
  notFound,
  failed,

  /// 取消了，或已经结束。
  idle;

  bool get busy =>
      this == checking ||
      this == downloading ||
      this == extracting ||
      this == installing;

  bool get cancellable => this == checking || this == downloading;
}

/// 系统按应用管理的权限，名字与 NativeBridge.swift 一致。
enum SystemPermission { notifications, microphone, camera }

enum PermissionState {
  granted,

  /// 用户拒绝了，或被管理策略禁止。
  denied,

  /// 系统还没问过，用到时会弹窗询问。
  undetermined,
}

/// 「登录 Mac 时自动打开」在系统里的状态，名字与 NativeBridge.swift 一致。
enum LoginItemState {
  enabled,
  disabled,

  /// 登记了，但要用户在系统设置里允许才生效。
  requiresApproval,
}

/// macOS 原生能力的 Dart 入口（方案 2.1），通道名 `secure_chat/push`。
///
/// 非桌面、原生端未实现或调用失败时，全部方法都是空操作，不抛异常。
/// 同一通道只能有一个 handler，它在 main.dart 的 _PushTapRouter 里。这里只能
/// 调用原生方法，**不要 setMethodCallHandler**，否则通知点击和推送 token 会失效。
class DesktopBridge {
  DesktopBridge._();

  static const _channel = MethodChannel('secure_chat/push');

  /// 失败时返回 null。日志只记方法名和错误，不记参数。
  static Future<Object?> _invoke(String method, [Object? arguments]) async {
    if (!DesktopCaps.isDesktop) return null;
    try {
      return await _channel.invokeMethod<Object?>(method, arguments);
    } catch (e) {
      DebugLogBuffer.instance.add('[DesktopBridge] $method 失败: $e');
      return null;
    }
  }

  /// 显示本地通知，首次调用前由原生请求授权。同一个 [id] 后到的替换先到的。
  /// [payload] 与现有推送的形状一致（type、from_user_id、conversation_id、
  /// from_display_name、group_id），点击后原样交给 _PushTapRouter。
  static Future<void> showNotification({
    required String id,
    required String title,
    required String body,
    required Map<String, dynamic> payload,
  }) async {
    await _invoke('showNotification', {
      'id': id,
      'title': title,
      'body': body,
      'payload': {
        for (final e in payload.entries)
          if (e.value != null) e.key: e.value,
      },
    });
  }

  /// 清掉通知中心里已投递的全部通知，登出时用。
  static Future<void> clearNotifications() async {
    await _invoke('clearNotifications');
  }

  /// 撤回一条通知，[id] 与 [showNotification] 的相同。还在等授权、没弹出来的也不再弹。
  static Future<void> cancelNotification(String id) async {
    await _invoke('cancelNotification', id);
  }

  /// Dock 图标持续跳动，直到应用被激活或 [cancelAttention]。应用在前台时不跳。
  static Future<void> requestAttention() async {
    await _invoke('requestAttention');
  }

  static Future<void> cancelAttention() async {
    await _invoke('cancelAttention');
  }

  /// 通话开始、结束时调用。为 true 期间电脑不会闲置休眠；此时请求退出，原生会先发
  /// [quitRequested]，等 [confirmQuit]，最多等 2 秒就直接退出。
  static Future<void> setCallActive(bool active) async {
    await _invoke('setCallActive', active);
  }

  /// 收到 [quitRequested] 并挂断后调用，应用随即退出。没有待处理的退出时不起作用。
  static Future<void> confirmQuit() async {
    await _invoke('confirmQuit');
  }

  /// 麦克风权限还没决定过，用到时系统会弹窗询问。查不到返回 false。
  static Future<bool> microphoneUndetermined() async =>
      await _invoke('microphoneUndetermined') == true;

  /// 打开系统设置里的麦克风隐私页。
  static Future<void> openMicrophoneSettings() async {
    await _invoke('openMicrophoneSettings');
  }

  /// 通知、麦克风、摄像头的授权状态。只查询，不会弹授权框。读不到的不在结果里。
  static Future<Map<SystemPermission, PermissionState>> permissions() async {
    final data = await _invoke('permissions');
    if (data is! Map) return const {};
    final states = PermissionState.values.asNameMap();
    return {
      for (final kind in SystemPermission.values)
        if (states[data[kind.name]] case final state?) kind: state,
    };
  }

  /// 向系统申请通知权限，还没问过时会弹授权框，只在用户点了之后调用。用户选完才返回。
  static Future<void> requestNotifications() async {
    await _invoke('requestNotifications');
  }

  /// 打开系统设置里 [kind] 对应的页面。
  static Future<void> openSystemSettings(SystemPermission kind) async {
    await _invoke('openSystemSettings', kind.name);
  }

  static LoginItemState? _loginItemState(Object? name) =>
      LoginItemState.values.asNameMap()[name];

  /// 登录 Mac 时会不会自动打开。系统低于 macOS 13 或读不到时返回 null。
  static Future<LoginItemState?> loginItem() async =>
      _loginItemState(await _invoke('loginItem'));

  /// 登记或取消登录时自动打开，返回改完后系统里的状态。没改成返回 null。
  static Future<LoginItemState?> setLoginItem(bool on) async =>
      _loginItemState(await _invoke('setLoginItem', on));

  /// 打开系统设置里的「登录项」。
  static Future<void> openLoginItemSettings() async {
    await _invoke('openLoginItemSettings');
  }

  /// Dock 角标。0 清空，超过 99 由原生显示 99+。
  static Future<void> setBadge(int count) async {
    await _invoke('setBadge', count);
  }

  /// 读不到或图片过大时按空处理，原因只进日志。文件夹不在 files 里。
  static Future<DesktopClipboard> readClipboard() async {
    final data = await _invoke('readClipboard');
    if (data is! Map) return const DesktopClipboard();
    final files = data['files'];
    final image = data['imagePng'];
    return DesktopClipboard(
      files: files is List ? files.whereType<String>().toList() : const [],
      imagePng: image is Uint8List && image.isNotEmpty ? image : null,
    );
  }

  /// 在访达中显示 [path]。
  static Future<void> revealInFinder(String path) async {
    await _invoke('revealInFinder', path);
  }

  /// 让 Sparkle 下载、验签并准备安装，进度看 [updatePhase]。已经在进行就只把进度再发一次。
  /// 返回 false 表示用不了（没有配置更新地址等），调用方改为打开下载页。
  /// 下载好之后没有点安装就退出应用：[force] 时退出后装上，否则不装。
  static Future<bool> startUpdate({required bool force}) async =>
      await _invoke('startUpdate', force) == true;

  /// 已经下载好了但不装，只在 [DesktopUpdatePhase.ready] 时有效。之后还能再更新。
  static Future<void> discardUpdate() async {
    await _invoke('discardUpdate');
  }

  /// 安装并重新打开应用，只在 [DesktopUpdatePhase.ready] 时有效。
  static Future<void> installUpdate() async {
    await _invoke('installUpdate');
  }

  /// 取消检查或下载，别的阶段不起作用。
  static Future<void> cancelUpdate() async {
    await _invoke('cancelUpdate');
  }

  static final _updatePhase =
      ValueNotifier<(DesktopUpdatePhase, int)>((DesktopUpdatePhase.idle, 0));

  /// 升级走到哪一步，和下载的百分比。
  static ValueListenable<(DesktopUpdatePhase, int)> get updatePhase =>
      _updatePhase;

  /// 由 main.dart 的通道 handler 收到 onUpdatePhase 时调用。
  static void dispatchUpdatePhase(Object? arguments) {
    if (arguments is! Map) return;
    final phase = DesktopUpdatePhase.values.asNameMap()[arguments['phase']];
    final percent = arguments['percent'];
    if (phase != null) _updatePhase.value = (phase, percent is int ? percent : 0);
  }

  static final _menuCommands = StreamController<String>.broadcast();

  /// 通话中请求退出（⌘Q、关机、安装更新后重启）时，[menuCommands] 收到的命令。
  static const quitRequested = 'quit_requested';

  /// 关窗口、最小化、⌘H 之后，[menuCommands] 收到的命令。只是被别的窗口挡住时没有，
  /// 那种情况 Flutter 的生命周期也报 hidden，分不出来。
  static const windowHidden = 'window_hidden';

  /// 应用菜单「检查更新…」的命令，由 UpdateCoordinator 处理。
  static const checkUpdates = 'check_updates';

  /// 应用菜单发来的命令 `settings`（DesktopShell 订阅）、[checkUpdates]，以及 [quitRequested]、
  /// [windowHidden]。
  static Stream<String> get menuCommands => _menuCommands.stream;

  /// 由 main.dart 的通道 handler 收到 onMenuCommand 时调用。
  static void dispatchMenuCommand(String name) => _menuCommands.add(name);
}
