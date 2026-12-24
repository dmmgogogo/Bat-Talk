// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../theme/app_skin.dart';
import '../widgets/centered_scroll.dart';

/// 上次登出清除到一半应用就退出了，而且登录态还在：由 main.dart 单独 runApp，
/// 用户选了继续清除还是保留之后才进应用（方案 3.3）。
class UnfinishedLogoutScreen extends StatefulWidget {
  const UnfinishedLogoutScreen({
    super.key,
    required this.onErase,
    required this.onKeep,
  });

  /// 继续清除，然后启动应用。
  final Future<void> Function() onErase;

  /// 保留密钥和登录态，然后启动应用。
  final Future<void> Function() onKeep;

  @override
  State<UnfinishedLogoutScreen> createState() => _UnfinishedLogoutScreenState();
}

class _UnfinishedLogoutScreenState extends State<UnfinishedLogoutScreen> {
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(AppLanguageNotifier.currentLanguage());
    return MaterialApp(
      title: 'Bat Talk',
      debugShowCheckedModeBanner: false,
      theme: AppSkin.classicBlueTheme(),
      darkTheme: AppSkin.classicNightTheme(),
      home: Builder(builder: (context) {
        final theme = Theme.of(context);
        return Scaffold(
          body: CenteredScroll(
            padding: const EdgeInsets.all(24),
            maxWidth: DesktopLayout.enabled ? 360 : 420,
            child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(text.t('desktop_logout_unfinished_title'),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleLarge),
                    const SizedBox(height: 12),
                    Text(text.t('desktop_logout_unfinished_body'),
                        style: theme.textTheme.bodyMedium),
                    const SizedBox(height: 24),
                    FilledButton(
                      onPressed: _busy ? null : () => _run(widget.onKeep),
                      child: Text(text.t('desktop_logout_unfinished_keep')),
                    ),
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: _busy ? null : () => _run(widget.onErase),
                      style: TextButton.styleFrom(
                          foregroundColor: theme.colorScheme.error),
                      child: Text(text.t('desktop_logout_confirm_action')),
                    ),
                  ],
            ),
          ),
        );
      }),
    );
  }
}
