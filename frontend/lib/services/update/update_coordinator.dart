// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:hive/hive.dart';

import '../../config/app_config.dart';
import '../../main.dart' show navigatorKey;
import '../../ui/route_stack.dart';
import '../../ui/i18n/app_language_provider.dart';
import '../../ui/i18n/app_text.dart';
import '../../ui/widgets/upgrade_dialog.dart';
import '../chat_visibility.dart';
import '../desktop_bridge.dart';
import '../update_service.dart';
import '../../utils/dialogs.dart';
import '../../ui/widgets/tg/tg_confirm.dart';
import 'android_apk_installer.dart';
import 'release_manifest.dart';

/// 升级检查的时机、聊天列表上的提醒和弹窗（方案 4.6），各平台一致。
///
/// 可选升级不弹窗：[banner] 不为空时聊天列表显示一条提醒，用户点了才打开弹窗。
/// 强制升级只看签名清单的 min_build，弹窗关不掉；通话中先不弹，结束后再弹。
class UpdateCoordinator {
  UpdateCoordinator._();

  static final UpdateCoordinator instance = UpdateCoordinator._();

  static const Duration _interval = Duration(hours: 6);
  static const Duration _resumeInterval = Duration(hours: 1);

  /// 启动页最多为清单等这么久，没取到就进入应用后再查。
  static const Duration _launchTimeout = Duration(seconds: 4);

  /// settingsBox 里记着用户关掉的是哪个版本的提醒，下个版本照常出现。
  static const String _closedBannerKey = 'update_banner_closed';

  final ValueNotifier<UpdateStatus?> _status = ValueNotifier(null);

  /// 最近一次检查的结果，没查过为 null。红点看它的 latest。
  ValueListenable<UpdateStatus?> get status => _status;

  final ValueNotifier<ReleaseInfo?> _banner = ValueNotifier(null);

  /// 聊天列表上要提醒的版本，不提醒时为 null。
  ValueListenable<ReleaseInfo?> get banner => _banner;

  final ValueNotifier<bool> _inCall = ValueNotifier(false);

  /// 有没有来电或通话，main.dart 设好。
  bool Function() isInCall = () => false;

  @visibleForTesting
  Future<UpdateStatus> Function(Duration? manifestTimeout) runCheck =
      _defaultCheck;

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  static Future<UpdateStatus> _defaultCheck(Duration? manifestTimeout) =>
      manifestTimeout == null
          ? UpdateService().check()
          : UpdateService().check(manifestTimeout: manifestTimeout);

  Future<UpdateStatus>? _running;
  DateTime? _lastCheck;
  Timer? _timer;
  Route<void>? _dialog;
  StreamSubscription<String>? _menuCommands;

  /// 测试之间还原，顺带停掉定时检查。
  @visibleForTesting
  void debugReset() {
    _timer?.cancel();
    _timer = null;
    _running = null;
    _lastCheck = null;
    _dialog = null;
    ApkDownload.instance.debugReset();
    _menuCommands?.cancel();
    _menuCommands = null;
    ChatVisibility.changes.removeListener(_keepForcedOnTop);
    _status.value = null;
    _banner.value = null;
    _inCall.value = false;
    isInCall = () => false;
    runCheck = _defaultCheck;
    now = DateTime.now;
  }

  /// 冷启动检查，启动页等它返回。不抛异常。
  Future<UpdateStatus> checkOnLaunch() => _check(_launchTimeout);

  /// 同一时间只查一次，后来的等同一个结果。
  Future<UpdateStatus> _check([Duration? manifestTimeout]) =>
      _running ??= _runCheck(manifestTimeout)
          .whenComplete(() => _running = null);

  Future<UpdateStatus> _runCheck(Duration? manifestTimeout) async {
    _lastCheck = now();
    final result = await runCheck(manifestTimeout);
    final known = _status.value;
    // 这次没查到不代表没有，保留之前查到的新版
    if (result.checkFailed && known?.latest != null) return known!;
    _setStatus(result);
    return result;
  }

  void _setStatus(UpdateStatus status) {
    _status.value = status;
    final latest = status.latest;
    _banner.value = latest == null ||
            status.force ||
            Hive.box(AppConfig.settingsBox).get(_closedBannerKey) ==
                latest.version
        ? null
        : latest;
    // 强制升级时弹窗不在也接着下载，不再强制就没人管了
    if (!status.force && !_dialogOpen) UpgradeDialog.cancelDownload();
  }

  /// 关掉提醒，这个版本不再显示；红点还在。
  void closeBanner() {
    final latest = _banner.value;
    if (latest == null) return;
    unawaited(
        Hive.box(AppConfig.settingsBox).put(_closedBannerKey, latest.version));
    _banner.value = null;
  }

  Future<void> _checkInBackground() async {
    await _check();
    _promptForced();
  }

  /// 强制升级时弹窗，可选升级什么都不做。[status] 只在还没查过时使用。
  Future<void> promptIfNeeded(BuildContext context, UpdateStatus status) async {
    if (_status.value == null) _setStatus(status);
    _inCall.value = isInCall();
    if (!_status.value!.force || _dialogOpen || _inCall.value) return;
    await _showDialog(context);
  }

  void _promptForced() {
    final status = _status.value;
    final context = navigatorKey.currentContext;
    if (status == null || context == null || !context.mounted) return;
    unawaited(promptIfNeeded(context, status));
  }

  /// 来电、接通、结束时由 main.dart 调用。通话中查到的强制升级在结束后弹出。
  void onCallChanged() {
    _inCall.value = isInCall();
    _promptForced();
    _keepForcedOnTop(); // 通话中打开的整页可能还盖着弹窗
  }

  /// 点聊天列表上的提醒时调用。
  void openDialog(BuildContext context) {
    if (!_dialogOpen) unawaited(_showDialog(context));
  }

  bool get _dialogOpen => _dialog?.isActive ?? false;

  /// 弹窗自己监听 [status]，途中变成强制升级就关不掉了，不用另开一个。
  Future<void> _showDialog(BuildContext context) {
    final navigator = Navigator.of(context, rootNavigator: true);
    final dialog = _dialog = tgDialogRoute<void>(
      navigator.context,
      settings: const IndependentRoute(),
      builder: (_) => UpgradeDialog(
        status: _status,
        inCall: _inCall,
        recheck: _check,
        onRemoved: _restoreForced,
      ),
    );
    return navigator.push(dialog);
  }

  /// 登录失效等情况会把整个页面栈换掉，强制升级的弹窗跟着没了，要重新弹出来。
  void _restoreForced() => _afterFrame(_promptForced);

  static void _afterFrame(VoidCallback action) => WidgetsBinding.instance
    ..addPostFrameCallback((_) => action())
    ..ensureVisualUpdate();

  /// 点通知等会在弹窗上面打开整页，等于绕过了强制升级：关掉重弹，回到最上面。
  void _keepForcedOnTop() {
    _afterFrame(() {
      final dialog = _dialog;
      if (dialog == null ||
          !dialog.isActive ||
          !(_status.value?.force ?? false) ||
          isInCall() ||
          !appRouteStack.pageAbove(dialog)) {
        return;
      }
      dialog.navigator?.removeRoute(dialog); // 移除后由 _restoreForced 重弹
    });
  }

  /// 启动流程走完时调用：弹出强制升级，启动每 6 小时一次的检查，接收应用菜单的「检查更新…」，清理
  /// 下载过的安装包。可以重复调用。
  void start() {
    _afterFrame(_promptForced);
    if (_timer != null) return;
    _timer = Timer.periodic(_interval, (_) => _checkInBackground());
    ChatVisibility.changes.addListener(_keepForcedOnTop);
    _menuCommands = DesktopBridge.menuCommands.listen((name) {
      final context = navigatorKey.currentContext;
      if (name == DesktopBridge.checkUpdates &&
          context != null &&
          context.mounted) {
        unawaited(checkManually(context));
      }
    });
    final status = _status.value;
    if (UpdateService.platform == ReleasePlatform.android) {
      unawaited(AndroidApkInstaller.cleanUp(keep: status?.latest?.file));
    }
    // 启动页等的时间短，没取到清单就现在补查
    if (status?.checkFailed ?? false) _checkInBackground();
  }

  /// 应用回到前台时调用，距上次检查超过 1 小时就再查一次。
  void onResumed() {
    final last = _lastCheck;
    // 还没做过启动检查时不抢先；取绝对值是防止系统时间被往回调后一直不查
    if (_timer == null || last == null) return;
    onCallChanged(); // 没有收到通话结束的，在这里补弹
    if (now().difference(last).abs() > _resumeInterval) _checkInBackground();
  }

  /// 「检查更新」行和 Mac 应用菜单的「检查更新…」：马上查一次，有新版就弹窗，没有就提示
  /// 已是最新。
  Future<void> checkManually(BuildContext context) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final status = await _check();
    if (!context.mounted || _dialogOpen) return;
    _inCall.value = isInCall();
    final waiting = status.force && _inCall.value;
    if (status.available && !waiting) {
      // 不等弹窗关闭，「检查更新」行到这里就算查完
      unawaited(_showDialog(context));
      return;
    }
    final t = AppText(AppLanguageNotifier.currentLanguage());
    if (messenger == null || !messenger.mounted) return;
    showToastOn(
      messenger,
      t.t(waiting
          ? 'upgrade_after_call'
          : status.checkFailed
              ? 'update_check_failed'
              : 'update_latest'),
      kind: status.checkFailed && !waiting ? ToastKind.error : null,
    );
  }
}
