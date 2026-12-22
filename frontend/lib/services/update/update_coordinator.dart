import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../ui/widgets/upgrade_dialog.dart';
import '../update_service.dart';

/// 升级检查的时机和弹窗（方案 4.6）。main.dart 只调这里的方法，U2 填写时不用改它。
///
/// 现在与改造前相同：冷启动查一次，低于最低版本就弹窗。
class UpdateCoordinator {
  UpdateCoordinator._();

  static final UpdateCoordinator instance = UpdateCoordinator._();

  final ValueNotifier<UpdateStatus?> _status = ValueNotifier(null);

  /// 最近一次检查的结果，没查过为 null。UpdateTile 的红点读它。
  ValueListenable<UpdateStatus?> get status => _status;

  /// 冷启动检查，启动页等它返回。不抛异常。
  Future<UpdateStatus> checkOnLaunch() async =>
      _status.value = await UpdateService().check();

  bool _prompted = false;

  /// [status] 有新版时弹窗，强制升级的弹窗关不掉。现在每次启动最多弹一次，
  /// U2 改成可选升级每个版本只弹一次。
  Future<void> promptIfNeeded(BuildContext context, UpdateStatus status) async {
    if (!status.available || _prompted) return;
    _prompted = true;
    await showDialog<void>(
      context: context,
      barrierDismissible: !status.force,
      builder: (_) => UpgradeDialog(
        force: status.force,
        message: status.message ?? '',
        storeUrl: status.storeUrl,
      ),
    );
  }

  /// 首屏显示后调用一次，U2 在这里启动每 6 小时一次的检查。可以重复调用。
  void start() {}

  /// 应用回到前台时调用，U2 在这里判断距上次是否超过 1 小时。
  void onResumed() {}

  /// 「检查更新」行点击时调用：马上查一次，有新版就弹窗，没有就提示已是最新；
  /// macOS 改为调 DesktopBridge.checkForUpdates。U2 填写。
  Future<void> checkManually(BuildContext context) async {}
}
