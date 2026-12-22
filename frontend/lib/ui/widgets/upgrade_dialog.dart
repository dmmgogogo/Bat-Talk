import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../config/app_config.dart';
import '../../services/desktop_bridge.dart';
import '../../services/update/android_apk_installer.dart';
import '../../services/update/release_manifest.dart';
import '../../services/update_service.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';

/// 升级弹窗，只由 UpdateCoordinator 打开。跟着 [status] 重建，强制升级时关不掉。
class UpgradeDialog extends StatefulWidget {
  const UpgradeDialog({
    super.key,
    required this.status,
    required this.recheck,
    this.onRemoved,
  });

  final ValueListenable<UpdateStatus?> status;

  /// 马上重新查一次，结果同时更新到 [status]。
  final Future<UpdateStatus> Function() recheck;

  /// 弹窗从界面上消失时调用，包括所在页面被整个替换掉。
  final VoidCallback? onRemoved;

  @visibleForTesting
  static AndroidApkInstaller installer = const AndroidApkInstaller();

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
  /// 正在下载时不为 null。
  CancelToken? _download;
  int _percent = 0;
  bool _checking = false;
  String? _error;

  UpdateStatus get _status => widget.status.value ?? const UpdateStatus();

  /// 有新版，或者没核对成、不能说已是最新。后一种不看服务器怎么说：重查时它也可能连不上。
  bool get _pending => _status.latest != null || _status.checkFailed;

  @override
  void dispose() {
    _download?.cancel();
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
        await _downloadAndInstall(latest);
      case ReleasePlatform.macos:
        if (!await DesktopBridge.checkForUpdates()) await _openInBrowser();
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

  Future<void> _downloadAndInstall(ReleaseInfo release) async {
    final cancel = CancelToken();
    setState(() {
      _download = cancel;
      _percent = 0;
    });
    final result = await UpgradeDialog.installer.downloadAndInstall(
      release,
      cancelToken: cancel,
      onProgress: (progress) {
        final percent = (progress * 100).floor();
        if (mounted && percent != _percent) setState(() => _percent = percent);
      },
    );
    if (!mounted) return;
    final t = AppText(AppLanguageNotifier.currentLanguage());
    setState(() {
      _download = null;
      _error = switch (result) {
        ApkInstallResult.installerOpened || ApkInstallResult.cancelled => null,
        ApkInstallResult.downloadFailed => t.t('upgrade_download_failed'),
        ApkInstallResult.verifyFailed => t.t('upgrade_verify_failed'),
        ApkInstallResult.openFailed => t.t('upgrade_open_failed'),
      };
    });
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<UpdateStatus?>(
        valueListenable: widget.status,
        builder: (context, _, __) => _buildDialog(context),
      );

  Widget _buildDialog(BuildContext context) {
    final language = AppLanguageNotifier.currentLanguage();
    final t = AppText(language);
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final force = _status.force;
    final latest = _status.latest;
    final downloading = _download != null;
    final notes = _status.notesFor(language.code);
    final android = UpdateService.platform == ReleasePlatform.android;
    final (title, body) = latest != null
        ? force
            ? ('upgrade_force_title', 'upgrade_force_message')
            : ('upgrade_title', 'upgrade_message')
        : (
            'update_check',
            _pending ? 'upgrade_recheck_failed' : 'update_latest'
          );

    return PopScope(
      canPop: !force && !downloading,
      child: AlertDialog(
        icon: Icon(Icons.system_update_alt, size: 40, color: cs.primary),
        title: Text(t.t(title), textAlign: TextAlign.center),
        content: SizedBox(
          width: 320,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (latest != null) ...[
                  Text(
                    t.t('upgrade_version').replaceAll(
                        '{version}', latest.version.split('+').first),
                    style: theme.textTheme.titleSmall,
                  ),
                  const SizedBox(height: 8),
                ],
                Text(t.t(_checking ? 'update_checking' : body)),
                if (android && _pending) ...[
                  const SizedBox(height: 8),
                  Text(t.t('upgrade_keep_app')),
                ],
                if (notes.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Text(t.t('upgrade_notes_title'),
                      style: theme.textTheme.titleSmall),
                  const SizedBox(height: 4),
                  for (final note in notes) Text('• $note'),
                ],
                if (downloading) ...[
                  const SizedBox(height: 16),
                  LinearProgressIndicator(value: _percent / 100),
                  const SizedBox(height: 6),
                  Text(t
                      .t('upgrade_downloading')
                      .replaceAll('{percent}', '$_percent')),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 16),
                  SelectableText(_error!, style: TextStyle(color: cs.error)),
                ],
              ],
            ),
          ),
        ),
        actions: downloading
            ? [
                TextButton(
                  onPressed: () => _download?.cancel(),
                  child: Text(t.t('upgrade_cancel_download')),
                ),
              ]
            : [
                if (latest == null ? _pending : android)
                  TextButton(
                    onPressed: _openInBrowser,
                    child: Text(t.t('upgrade_use_browser')),
                  ),
                if (!force)
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(t.t(
                        _pending ? 'upgrade_later' : 'patch_ready_ok')),
                  ),
                if (_pending)
                  FilledButton(
                    onPressed: _checking ? null : _update,
                    child: Text(t.t('upgrade_now')),
                  ),
              ],
      ),
    );
  }
}
