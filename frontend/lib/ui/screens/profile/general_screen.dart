// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../services/attachment_cache.dart';
import '../../../services/desktop_bridge.dart';
import '../../../services/desktop_prefs.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/settings/settings_dialogs.dart';
import '../../widgets/settings/settings_list.dart';

/// Mac 的「设置 → 通用」。权限和登录项都以系统读到的为准，打开页面、应用回到前台时重新读，
/// 不会弹系统的授权框。
class GeneralScreen extends ConsumerStatefulWidget {
  const GeneralScreen({super.key});

  @override
  ConsumerState<GeneralScreen> createState() => _GeneralScreenState();
}

class _GeneralScreenState extends ConsumerState<GeneralScreen> {
  late final AppLifecycleListener _lifecycle;
  Map<SystemPermission, PermissionState> _permissions = const {};

  /// 为空时不显示：系统低于 macOS 13，或读不到。
  LoginItemState? _loginItem;
  bool _changingLoginItem = false;

  /// 读不到时为空，不显示清理。
  int? _cacheSize;
  bool _clearing = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _refresh);
    _refresh();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  void _refresh() {
    unawaited(_load(DesktopBridge.permissions, (v) => _permissions = v));
    if (!_changingLoginItem) {
      unawaited(_load(DesktopBridge.loginItem, (v) {
        if (!_changingLoginItem) _loginItem = v;
      }));
    }
    unawaited(_load(AttachmentCache.size, (v) => _cacheSize = v));
  }

  Future<void> _load<T>(
      Future<T> Function() read, void Function(T value) apply) async {
    final value = await read();
    if (mounted) setState(() => apply(value));
  }

  AppText get _text => AppText(ref.read(appLanguageProvider));

  Future<void> _allowNotifications() async {
    await DesktopBridge.requestNotifications();
    if (mounted) _refresh();
  }

  Future<void> _setLoginItem(bool on) async {
    if (_changingLoginItem) return;
    _changingLoginItem = true;
    final changed = await DesktopBridge.setLoginItem(on);
    final now = changed ?? await DesktopBridge.loginItem();
    _changingLoginItem = false;
    if (!mounted) return;
    setState(() => _loginItem = now);
    if (changed == null) {
      showSnackBar(context, _text.t('general_login_failed'),
          kind: ToastKind.error);
    }
  }

  Future<void> _clearCache() async {
    final text = _text;
    final confirmed = await showSettingsConfirm(
      context,
      title: text.t('general_clear_cache'),
      messages: [text.t('general_clear_cache_confirm')],
      confirmText: text.t('general_clear_cache_action'),
      cancelText: text.t('cancel'),
    );
    if (confirmed != true || !mounted || _clearing) return;
    _clearing = true;
    final done = await AttachmentCache.clear();
    final size = await AttachmentCache.size();
    _clearing = false;
    if (!mounted) return;
    setState(() => _cacheSize = size);
    if (!done) {
      showSnackBar(context, text.t('general_clear_cache_failed'),
          kind: ToastKind.error);
    }
  }

  static String _formatSize(int bytes) {
    if (bytes <= 0) return '0 KB';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).ceil()} KB';
    final mb = bytes / (1024 * 1024);
    return mb < 1024
        ? '${mb.toStringAsFixed(1)} MB'
        : '${(mb / 1024).toStringAsFixed(1)} GB';
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final prefs = ref.watch(desktopPrefsProvider);
    void set(DesktopPref pref, bool on) =>
        unawaited(ref.read(desktopPrefsProvider.notifier).set(pref, on));

    Widget toggle(DesktopPref pref, String title) => SettingsSwitchRow(
          title: text.t(title),
          value: prefs[pref]!,
          onChanged: (on) => set(pref, on),
        );
    Widget sendKey(bool command, String title) => SettingsChoiceRow(
          title: text.t(title),
          selected: prefs[DesktopPref.commandReturn] == command,
          onTap: () => set(DesktopPref.commandReturn, command),
        );
    Widget button(String label, VoidCallback onPressed) => TextButton(
          style: TextButton.styleFrom(
            minimumSize: Size.zero,
            // 文字右边和下面的开关对齐
            padding: const EdgeInsets.fromLTRB(8, 4, 0, 4),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: onPressed,
          child: Text(text.t(label)),
        );
    // 系统那边没有允许：说明加一个打开系统设置的按钮，[cancel] 不为空时再加「取消」
    Widget blocked(String title, VoidCallback open, {VoidCallback? cancel}) =>
        SettingsRow(
          title: text.t(title),
          titleColor: Theme.of(context).colorScheme.error,
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            if (cancel != null) ...[
              button('cancel', cancel),
              const SizedBox(width: 8),
            ],
            button('general_open_system', open),
          ]),
        );
    Widget permission(SystemPermission kind, String title) {
      final state = _permissions[kind];
      return SettingsRow(
        title: text.t(title),
        value: switch (state) {
          PermissionState.granted => text.t('general_allowed'),
          PermissionState.denied => text.t('general_denied'),
          PermissionState.undetermined => text.t('general_not_asked'),
          null => null,
        },
        onTap: state == PermissionState.denied
            ? () => unawaited(DesktopBridge.openSystemSettings(kind))
            : null,
      );
    }

    final loginItem = _loginItem, cacheSize = _cacheSize;
    return SettingsPage(title: text.t('general_settings'), children: [
      SettingsGroup(
        header: text.t('general_notifications'),
        footer: text.t('general_notify_note'),
        children: [
          if (_permissions[SystemPermission.notifications] ==
              PermissionState.denied)
            blocked(
                'general_notify_denied',
                () => unawaited(DesktopBridge.openSystemSettings(
                    SystemPermission.notifications))),
          if (_permissions[SystemPermission.notifications] ==
              PermissionState.undetermined)
            SettingsRow(
              title: text.t('general_notify_allow'),
              titleColor: Theme.of(context).colorScheme.primary,
              onTap: () => unawaited(_allowNotifications()),
            ),
          toggle(DesktopPref.notifications, 'general_notify'),
          toggle(DesktopPref.sound, 'general_sound'),
          toggle(DesktopPref.dockBadge, 'general_badge'),
        ],
      ),
      SettingsGroup(header: text.t('general_send'), children: [
        sendKey(false, 'general_send_return'),
        sendKey(true, 'general_send_command'),
      ]),
      if (loginItem != null)
        SettingsGroup(header: text.t('general_startup'), children: [
          SettingsSwitchRow(
            title: text.t('general_login_item'),
            // 还没批准时登录后不会打开，不能显示成开着
            value: loginItem == LoginItemState.enabled,
            onChanged: (on) => unawaited(_setLoginItem(on)),
          ),
          if (loginItem == LoginItemState.requiresApproval)
            blocked('general_login_approval',
                () => unawaited(DesktopBridge.openLoginItemSettings()),
                cancel: () => unawaited(_setLoginItem(false))),
        ]),
      if (_permissions.isNotEmpty)
        SettingsGroup(header: text.t('general_call_permissions'), children: [
          permission(SystemPermission.microphone, 'general_microphone'),
          permission(SystemPermission.camera, 'general_camera'),
        ]),
      if (cacheSize != null)
        SettingsGroup(
          header: text.t('general_storage'),
          footer: text.t('general_clear_cache_note'),
          children: [
            SettingsRow(
              title: text.t('general_clear_cache'),
              value: _formatSize(cacheSize),
              onTap: cacheSize > 0 ? _clearCache : null,
            ),
          ],
        ),
    ]);
  }
}
