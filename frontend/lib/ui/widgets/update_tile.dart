import 'package:flutter/material.dart';

import '../../config/app_config.dart';
import '../../services/update/update_coordinator.dart';
import '../../services/update_service.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';

/// 「我的」页里的「检查更新」行（方案 4.6）：有新版时带红点，点击调
/// UpdateCoordinator.instance.checkManually。不需要参数，放进列表即可。
class UpdateTile extends StatefulWidget {
  const UpdateTile({super.key});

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
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return InkWell(
      onTap: _checking ? null : _check,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: [
            Icon(Icons.system_update_alt, size: 20, color: cs.onSurfaceVariant),
            const SizedBox(width: 16),
            Expanded(
              child: Text(t.t(_checking ? 'update_checking' : 'update_check'),
                  style: theme.textTheme.bodyLarge
                      ?.copyWith(fontWeight: FontWeight.w500)),
            ),
            ValueListenableBuilder<UpdateStatus?>(
              valueListenable: UpdateCoordinator.instance.status,
              builder: (_, status, __) => status == null || !status.available
                  ? const SizedBox.shrink()
                  : Container(
                      key: const ValueKey('update_dot'),
                      width: 8,
                      height: 8,
                      margin: const EdgeInsets.only(right: 8),
                      decoration: BoxDecoration(
                          color: cs.error, shape: BoxShape.circle),
                    ),
            ),
            Text(AppConfig.appVersion.split('+').first,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: cs.onSurfaceVariant)),
            Icon(Icons.chevron_right,
                size: 20, color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
          ],
        ),
      ),
    );
  }
}
