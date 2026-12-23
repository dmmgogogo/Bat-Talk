import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:hive/hive.dart';

import '../../config/app_config.dart';
import '../../main.dart' show navigatorKey;
import '../../platform/desktop_caps.dart';
import '../../ui/route_stack.dart';
import '../../ui/i18n/app_language_provider.dart';
import '../../ui/i18n/app_text.dart';
import '../../ui/widgets/upgrade_dialog.dart';
import '../desktop_bridge.dart';
import '../update_service.dart';
import 'android_apk_installer.dart';
import 'release_manifest.dart';

/// 升级检查的时机和弹窗（方案 4.6）。main.dart 只调这里的方法。
///
/// 强制升级只看签名清单的 min_build。服务器说版本过低而清单核对不了时，只弹一个
/// 可以关掉的提示。
///
/// macOS 的可选升级由 Sparkle 自己提示，这里只更新红点；强制升级仍由这里弹窗。
class UpdateCoordinator {
  UpdateCoordinator._();

  static final UpdateCoordinator instance = UpdateCoordinator._();

  static const Duration _interval = Duration(hours: 6);
  static const Duration _resumeInterval = Duration(hours: 1);

  /// 启动页最多为清单等这么久，没取到就进入应用后再查。
  static const Duration _launchTimeout = Duration(seconds: 4);

  /// 都存在 settingsBox：清单里已提示过的版本；「核对不了新版本」是在本机哪个版本上
  /// 提示过的，每装一版最多一次，服务器改最低版本也不会反复弹。
  static const String _promptedVersionKey = 'update_prompted_version';
  static const String _promptedMinimumKey = 'update_prompted_minimum';

  final ValueNotifier<UpdateStatus?> _status = ValueNotifier(null);

  /// 最近一次检查的结果，没查过为 null。UpdateTile 的红点读它。
  ValueListenable<UpdateStatus?> get status => _status;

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

  /// 测试之间还原，顺带停掉定时检查。
  @visibleForTesting
  void debugReset() {
    _timer?.cancel();
    _timer = null;
    _running = null;
    _lastCheck = null;
    _dialog = null;
    _status.value = null;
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
    return _status.value = result;
  }

  Future<void> _checkInBackground() async {
    final status = await _check();
    final context = navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    await promptIfNeeded(context, status);
  }

  /// 有新版时弹窗：强制升级的弹窗关不掉；可选升级每个版本只弹一次。
  /// 弹窗显示的是最新的检查结果，[status] 只在还没查过时使用。
  Future<void> promptIfNeeded(BuildContext context, UpdateStatus status) async {
    final current = _status.value ??= status;
    if (!current.available || _dialogOpen) return;
    if (!current.force && (DesktopCaps.isDesktop || !_markPrompted(current))) {
      return;
    }
    await _showDialog(context);
  }

  bool get _dialogOpen => _dialog?.isActive ?? false;

  /// 记下这个版本已提示过，之前已经提示过时返回 false。
  bool _markPrompted(UpdateStatus status) {
    final latest = status.latest;
    final key = latest != null ? _promptedVersionKey : _promptedMinimumKey;
    final version = latest?.version ?? AppConfig.appVersion;
    final box = Hive.box(AppConfig.settingsBox);
    if (box.get(key) == version) return false;
    unawaited(box.put(key, version));
    return true;
  }

  /// 弹窗自己监听 [status]，途中变成强制升级就关不掉了，不用另开一个。
  Future<void> _showDialog(BuildContext context) {
    final navigator = Navigator.of(context, rootNavigator: true);
    final dialog = _dialog = DialogRoute<void>(
      context: navigator.context,
      settings: const IndependentRoute(),
      builder: (_) => UpgradeDialog(
        status: _status,
        recheck: _check,
        onRemoved: _restoreForced,
      ),
    );
    return navigator.push(dialog);
  }

  /// 登录失效等情况会把整个页面栈换掉，强制升级的弹窗跟着没了，要重新弹出来。
  void _restoreForced() {
    final status = _status.value;
    if (status == null || !status.force) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) promptIfNeeded(context, status);
    });
  }

  /// 首屏显示后调用一次：启动每 6 小时一次的检查，清理下载过的安装包。可以重复调用。
  void start() {
    if (_timer != null) return;
    _timer = Timer.periodic(_interval, (_) => _checkInBackground());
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
    if (now().difference(last).abs() > _resumeInterval) _checkInBackground();
  }

  /// 「检查更新」行点击时调用：马上查一次，有新版就弹窗，没有就提示已是最新；
  /// macOS 改为调 DesktopBridge.checkForUpdates。
  Future<void> checkManually(BuildContext context) async {
    if (DesktopCaps.isDesktop) {
      if (!await DesktopBridge.checkForUpdates()) {
        await UpgradeDialog.openExternal('${AppConfig.releaseBaseUrl}/');
      }
      return;
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    final status = await _check();
    if (!context.mounted || _dialogOpen) return;
    if (status.available) {
      if (!status.force) _markPrompted(status);
      // 不等弹窗关闭，「检查更新」行到这里就算查完
      unawaited(_showDialog(context));
      return;
    }
    final t = AppText(AppLanguageNotifier.currentLanguage());
    messenger?.showSnackBar(SnackBar(
      content: Text(
          t.t(status.checkFailed ? 'update_check_failed' : 'update_latest')),
    ));
  }
}
