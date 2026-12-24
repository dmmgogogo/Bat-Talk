// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart' show Listenable, ValueListenable;
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../config/app_config.dart';
import '../../services/desktop_bridge.dart';
import '../../services/update/android_apk_installer.dart';
import '../../services/update/release_manifest.dart';
import '../../services/update_service.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../../platform/desktop_caps.dart';
import '../theme/tg_metrics.dart';
import 'tg/tg_confirm.dart';

/// 升级弹窗，只由 UpdateCoordinator 打开。跟着 [status] 重建，强制升级时关不掉。
class UpgradeDialog extends StatefulWidget {
  const UpgradeDialog({
    super.key,
    required this.status,
    required this.recheck,
    this.inCall,
    this.onRemoved,
  });

  final ValueListenable<UpdateStatus?> status;

  /// 马上重新查一次，结果同时更新到 [status]。
  final Future<UpdateStatus> Function() recheck;

  /// 正在通话时强制升级的弹窗也能关，不挡住挂断；结束后会重新弹出。
  final ValueListenable<bool>? inCall;

  /// 弹窗从界面上消失时调用，包括所在页面被整个替换掉。
  final VoidCallback? onRemoved;

  @visibleForTesting
  static AndroidApkInstaller installer = const AndroidApkInstaller();

  /// 取消检查和下载；Mac 上已经下载好的也不装。
  static void cancelDownload() {
    ApkDownload.instance.cancel();
    final phase = DesktopBridge.updatePhase.value.$1;
    if (phase.cancellable) DesktopBridge.cancelUpdate();
    if (phase == DesktopUpdatePhase.ready) DesktopBridge.discardUpdate();
  }

  /// 用系统浏览器（或 TestFlight）打开。不先问 canLaunchUrl：它在 Android 11 以上
  /// 可能误报打不开。
  static Future<bool> openExternal(String url) async {
    try {
      return await launchUrl(Uri.parse(url),
          mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  @override
  State<UpgradeDialog> createState() => _UpgradeDialogState();
}

class _UpgradeDialogState extends State<UpgradeDialog> {
  final _apk = ApkDownload.instance;
  int _percent = 0;
  bool _checking = false;
  String? _error;

  UpdateStatus get _status => widget.status.value ?? const UpdateStatus();

  /// 有新版，或者没核对成、不能说已是最新。后一种不看服务器怎么说：重查时它也可能连不上。
  bool get _pending => _status.latest != null || _status.checkFailed;

  /// Mac 上 Sparkle 走到哪一步，见 DesktopBridge.updatePhase。
  late DesktopUpdatePhase _phase = DesktopBridge.updatePhase.value.$1;

  @override
  void initState() {
    super.initState();
    // 上一次的失败不带进新开的弹窗；已经下载好的可以接着装
    if (!_phase.busy && _phase != DesktopUpdatePhase.ready) {
      _phase = DesktopUpdatePhase.idle;
    }
    _percent = DesktopBridge.updatePhase.value.$2;
    DesktopBridge.updatePhase.addListener(_onPhase);
    _apk.addListener(_onApk);
  }

  void _onApk() {
    final t = AppText(AppLanguageNotifier.currentLanguage());
    setState(() => _error = switch (_apk.result) {
          ApkInstallResult.downloadFailed => t.t('upgrade_download_failed'),
          ApkInstallResult.verifyFailed => t.t('upgrade_verify_failed'),
          ApkInstallResult.openFailed => t.t('upgrade_open_failed'),
          _ => null,
        });
  }

  void _onPhase() {
    final t = AppText(AppLanguageNotifier.currentLanguage());
    final (phase, percent) = DesktopBridge.updatePhase.value;
    setState(() {
      _phase = phase;
      _percent = percent;
      _error = switch (_phase) {
        DesktopUpdatePhase.notFound => t.t('upgrade_not_found'),
        DesktopUpdatePhase.failed => t.t('upgrade_download_failed'),
        _ => null,
      };
    });
  }

  @override
  void dispose() {
    DesktopBridge.updatePhase.removeListener(_onPhase);
    _apk.removeListener(_onApk);
    // 强制升级的弹窗会重新弹出，下载接着走；可选的关掉就是不更新了
    if (!_status.force) UpgradeDialog.cancelDownload();
    widget.onRemoved?.call();
    super.dispose();
  }

  Future<void> _update() async {
    setState(() => _error = null);
    if (_status.latest == null) {
      // 没有核对过的清单就没有可装的版本，先重查
      setState(() => _checking = true);
      await widget.recheck();
      if (!mounted) return;
      setState(() => _checking = false);
    }
    final latest = _status.latest;
    if (latest == null) return; // 界面按 _status 显示核对不了或已是最新
    switch (UpdateService.platform) {
      case ReleasePlatform.android:
        await _apk.start(UpgradeDialog.installer, latest);
      case ReleasePlatform.macos:
        if (!await DesktopBridge.startUpdate(force: _status.force)) {
          await _openInBrowser();
        }
      default:
        await _openInBrowser();
    }
  }

  Future<void> _openInBrowser() async {
    final url = _status.storeUrl ?? '${AppConfig.releaseBaseUrl}/';
    // 打不开时把地址显示出来，用户可以自己输入
    if (!await UpgradeDialog.openExternal(url) && mounted) {
      setState(() => _error = url);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([widget.status, widget.inCall]),
        builder: (context, _) => _buildDialog(context),
      );

  /// 更新说明：浅色圆角框，一条一行，折行对齐文字。
  Widget _notes(List<String> notes, ColorScheme cs) => DecoratedBox(
        decoration: BoxDecoration(
          color: cs.onSurface.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
          child: Column(children: [
            for (final note in notes)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('•  '),
                  Expanded(child: Text(note)),
                ]),
              ),
          ]),
        ),
      );

  Widget _buildDialog(BuildContext context) {
    final language = AppLanguageNotifier.currentLanguage();
    final t = AppText(language);
    final cs = Theme.of(context).colorScheme;
    final force = _status.force && !(widget.inCall?.value ?? false);
    final latest = _status.latest;
    final downloading =
        _apk.active || _phase == DesktopUpdatePhase.downloading;
    final busy = _apk.active || _phase.busy;
    final percent = _apk.active ? _apk.percent : _percent;
    final ready = _phase == DesktopUpdatePhase.ready;
    final notes = _status.notesFor(language.code);
    final android = UpdateService.platform == ReleasePlatform.android;
    final secondary = TgColors.of(context).secondary;
    final mac = DesktopLayout.enabled;
    final iconSize = mac ? 52.0 : 60.0;
    // 有新版时标题就是版本号；没有核对过的新版时说明查到了什么
    final message = _checking
        ? 'update_checking'
        : latest == null
            ? (_pending ? 'upgrade_recheck_failed' : 'update_latest')
            : force
                ? 'upgrade_force_message'
                : null;
    final size = latest?.size;

    return PopScope(
      canPop: !force && !busy,
      child: TgDialog(
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(iconSize * 0.225),
          child: Image.asset('assets/icon/app_icon.png',
              width: iconSize, height: iconSize, cacheWidth: 180),
        ),
        title: latest == null
            ? t.t('update_check')
            : '${AppConfig.appName} ${latest.version.split('+').first}',
        width: mac ? 300 : 320,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (latest != null)
              Text(
                [
                  if (size != null) '${(size / 1e6).toStringAsFixed(1)} MB',
                  t.t('upgrade_current').replaceAll(
                      '{version}', AppConfig.appVersion.split('+').first),
                ].join(' · '),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: mac ? 12 : 13.5, color: secondary),
              ),
            if (message != null) ...[
              if (latest != null) const SizedBox(height: 10),
              Text(t.t(message), textAlign: TextAlign.center),
            ],
            if (notes.isNotEmpty) ...[
              const SizedBox(height: 14),
              _notes(notes, cs),
            ],
            if (android && _pending) ...[
              const SizedBox(height: 10),
              Text(t.t('upgrade_keep_app'),
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: secondary)),
            ],
            if (busy) ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(
                value: downloading ? percent / 100 : null,
                minHeight: 6,
                borderRadius: BorderRadius.circular(3),
                color: cs.primary,
                backgroundColor: cs.onSurface.withValues(alpha: 0.10),
              ),
              const SizedBox(height: 7),
              DefaultTextStyle.merge(
                style: TextStyle(
                    fontSize: mac ? 12 : 13.5,
                    color: secondary,
                    fontFeatures: const [FontFeature.tabularFigures()]),
                child: Row(children: [
                  Expanded(
                    child: Text(t.t(downloading
                        ? 'upgrade_downloading'
                        : switch (_phase) {
                            DesktopUpdatePhase.extracting =>
                              'upgrade_verifying',
                            DesktopUpdatePhase.installing =>
                              'upgrade_installing',
                            _ => 'update_checking',
                          })),
                  ),
                  if (downloading) Text('$percent%'),
                ]),
              ),
            ],
            if (ready) ...[
              const SizedBox(height: 14),
              Text(
                  t.t(_status.force ? 'upgrade_ready_force' : 'upgrade_ready'),
                  textAlign: TextAlign.center),
            ],
            if (_error != null) ...[
              const SizedBox(height: 14),
              SelectableText(_error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cs.error)),
            ],
          ],
        ),
        actions: busy
            ? [
                if (_apk.active || _phase.cancellable)
                  TgDialogButton(t.t('upgrade_cancel_download'),
                      onPressed: UpgradeDialog.cancelDownload),
              ]
            : [
                if (_pending)
                  TgDialogButton(
                    t.t(ready ? 'upgrade_install_relaunch' : 'upgrade_now'),
                    primary: true,
                    onPressed: _checking
                        ? null
                        : ready
                            ? DesktopBridge.installUpdate
                            : _update,
                  ),
                if (latest == null
                    ? _pending
                    : android ||
                        _phase == DesktopUpdatePhase.notFound ||
                        _phase == DesktopUpdatePhase.failed)
                  TgDialogButton(t.t('upgrade_use_browser'),
                      onPressed: _openInBrowser),
                if (!force)
                  TgDialogButton(
                      t.t(_pending ? 'upgrade_later' : 'patch_ready_ok'),
                      onPressed: () => Navigator.of(context).pop()),
              ],
      ),
    );
  }
}
