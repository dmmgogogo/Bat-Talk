// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../config/app_config.dart';
import '../../services/update/update_coordinator.dart';
import '../../services/update_service.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../theme/tg_chat_metrics.dart';
import 'settings/settings_list.dart';

/// 设置页里的「检查更新」行（方案 4.6）：有新版时带红点，点击调
/// UpdateCoordinator.instance.checkManually。不需要参数，放进列表即可。
class UpdateTile extends StatefulWidget implements SettingsSeparated {
  const UpdateTile({super.key});

  @override
  double get separatorIndent => TgChat.settingsDivider;

  @override
  State<UpdateTile> createState() => _UpdateTileState();
}

class _UpdateTileState extends State<UpdateTile> {
  bool _checking = false;

  Future<void> _check() async {
    setState(() => _checking = true);
    try {
      await UpdateCoordinator.instance.checkManually(context);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppText(AppLanguageNotifier.currentLanguage());
    return ValueListenableBuilder<UpdateStatus?>(
      valueListenable: UpdateCoordinator.instance.status,
      builder: (context, status, _) => SettingsRow(
        icon: Icons.system_update_alt,
        iconColor: SettingsIconColors.blue,
        title: t.t(_checking ? 'update_checking' : 'update_check'),
        value: AppConfig.appVersion.split('+').first,
        trailing: status?.latest == null
            ? null
            : Container(
                key: const ValueKey('update_dot'),
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.error,
                    shape: BoxShape.circle),
              ),
        onTap: _checking ? null : _check,
      ),
    );
  }
}
