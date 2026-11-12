import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../../../models/group_model.dart';
import '../../../services/group_service.dart';
import '../../../services/message_cache_service.dart';
import '../../../services/key_migration/key_migration_service.dart';
import '../../../services/key_migration/migration_flow.dart';
import '../../../services/signal_protocol_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';

/// 旧手机：「我的 → 迁移到新手机」。
///
/// 先列出这次带不上的群，用户确认后出码：二维码 + 大字 PIN，[kMigrationCodeTtl] 后失效。
/// 离开页面或 App 切到后台时清掉码和 PIN；页面销毁时把内存里的私钥和群密钥副本清零。
class ExportMigrationScreen extends ConsumerStatefulWidget {
  const ExportMigrationScreen({super.key});

  @override
  ConsumerState<ExportMigrationScreen> createState() =>
      _ExportMigrationScreenState();
}

class _ExportMigrationScreenState extends ConsumerState<ExportMigrationScreen>
    with WidgetsBindingObserver {
  MigrationExportPlan? _plan;
  Map<int, String> _groupNames = const {};
  bool _loading = true;
  String? _loadError;

  bool _generating = false;

  /// 生成途中切到过后台：生成完直接作废，不显示
  bool _discardPendingCode = false;
  String? _code;
  String? _pin;
  QrCode? _qr;
  bool _expired = false;
  int _secondsLeft = 0;
  Timer? _timer;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadPlan();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _clearCode();
    _plan?.wipe();
    _plan = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) return;
    // 切到后台就让码失效，回来要重新生成；正在生成时切走，生成完也不显示
    if (_generating) _discardPendingCode = true;
    if (_code != null) _expire();
  }

  Future<void> _loadPlan() async {
    final text = _text;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final myId = SignalProtocolService().currentUserId;
      if (myId == null) throw StateError('SignalProtocolService 未初始化');
      // 群主身份必须从服务器拿到：判断错了会把「会丢失」的群标成「能拉回」
      final List<Group> groups = await GroupService().getUserGroups();
      // 最近活跃：按本地缓存里每个群最新一条消息的 id 排（群消息 id 全局自增）；
      // 没有缓存消息的群不放进列表，buildExportPlan 会把它们排在最后
      final cache = MessageCacheService();
      final latestId = <int, int>{};
      for (final g in groups) {
        final id = await cache.getGroupLatestMessageId(g.id);
        if (id != null) latestId[g.id] = id;
      }
      final byActivity = latestId.keys.toList()
        ..sort((a, b) => latestId[b]!.compareTo(latestId[a]!));
      final plan = await KeyMigrationService().buildExportPlan(
        isOwnerByGroupId: {for (final g in groups) g.id: g.ownerId == myId},
        groupIdsByRecentActivity: byActivity,
      );
      if (!mounted) {
        plan.wipe();
        return;
      }
      setState(() {
        _plan?.wipe();
        _plan = plan;
        _groupNames = {for (final g in groups) g.id: g.groupName};
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = text.t(e is NoIdentityKeyException
            ? 'migration_err_no_local_key'
            : 'migration_export_load_failed');
      });
    }
  }

  Future<void> _generate() async {
    final plan = _plan;
    if (plan == null || _generating) return;
    final text = _text;
    _discardPendingCode = false;
    setState(() {
      _generating = true;
      _loadError = null;
    });
    try {
      final pin = generateMigrationPin();
      final code = await encodeMigrationInBackground(plan.payload, pin);
      final qr = buildMigrationQrCode(code);
      if (!mounted) return;
      if (_discardPendingCode) {
        setState(() => _expired = true);
        return;
      }
      _timer?.cancel();
      setState(() {
        _code = code;
        _pin = pin;
        _qr = qr;
        _expired = false;
        _secondsLeft = kMigrationCodeTtl.inSeconds;
      });
      _timer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted) return;
        if (_secondsLeft <= 1) {
          _expire();
        } else {
          setState(() => _secondsLeft--);
        }
      });
    } catch (_) {
      if (mounted) {
        setState(() => _loadError = text.t('migration_export_generate_failed'));
      }
    } finally {
      if (mounted) setState(() => _generating = false);
    }
  }

  void _clearCode() {
    _code = null;
    _pin = null;
    _qr = null;
  }

  void _expire() {
    _timer?.cancel();
    _timer = null;
    if (!mounted) return;
    setState(() {
      _clearCode();
      _expired = true;
    });
  }

  String _groupName(int id) =>
      _groupNames[id] ?? _text.t('migration_group_fallback').replaceAll('{id}', '$id');

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));

    return Scaffold(
      appBar: AppBar(title: Text(text.t('migration_export_title'))),
      body: AppSkin.background(
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24.0),
              child: Container(
                constraints: const BoxConstraints(maxWidth: 460),
                padding: const EdgeInsets.all(22),
                decoration: AppSkin.panelDecoration(context),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: _loading
                      ? [const Center(child: CircularProgressIndicator())]
                      : _code != null
                          ? _buildCodeStep(theme, text)
                          : _buildPlanStep(theme, text),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildPlanStep(ThemeData theme, AppText text) {
    final plan = _plan;
    final muted = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return [
      Icon(Icons.phonelink_setup, size: 44, color: theme.colorScheme.primary),
      const SizedBox(height: 12),
      Text(
        text.t('migration_export_heading'),
        textAlign: TextAlign.center,
        style: theme.textTheme.titleMedium,
      ),
      const SizedBox(height: 12),
      Text(text.t('migration_export_steps'), style: muted),
      if (plan != null) ...[
        const SizedBox(height: 16),
        Text(
          text
              .t('migration_export_included')
              .replaceAll('{count}', '${plan.included.length}'),
          style: theme.textTheme.bodyMedium,
        ),
        if (plan.notIncluded.isNotEmpty || plan.skipped.isNotEmpty) ...[
          const SizedBox(height: 12),
          if (plan.losesOwnerGroups)
            _noticeBox(theme, text.t('migration_export_owner_loss_warning'),
                error: true),
          const SizedBox(height: 8),
          Text(text.t('migration_export_not_included_title'),
              style: theme.textTheme.titleSmall),
          const SizedBox(height: 4),
          for (final g in plan.notIncluded)
            _groupLine(
              theme,
              _groupName(g.groupId),
              text.t(g.reason == NotIncludedReason.ownerLost
                  ? 'migration_reason_owner_lost'
                  : 'migration_reason_member_maybe'),
              error: g.reason == NotIncludedReason.ownerLost,
            ),
          for (final g in plan.skipped)
            _groupLine(
              theme,
              _groupName(g.groupId),
              text.t(g.isOwner
                  ? 'migration_reason_skipped_owner'
                  : 'migration_reason_skipped'),
              error: g.isOwner,
            ),
        ],
      ],
      const SizedBox(height: 16),
      _noticeBox(theme, text.t('migration_export_two_phones_notice')),
      if (_expired) ...[
        const SizedBox(height: 12),
        _noticeBox(theme, text.t('migration_export_expired')),
      ],
      if (_loadError != null) ...[
        const SizedBox(height: 12),
        _noticeBox(theme, _loadError!, error: true),
      ],
      const SizedBox(height: 20),
      if (plan == null)
        OutlinedButton(
          onPressed: _loadPlan,
          child: Text(text.t('retry')),
        )
      else
        ElevatedButton(
          onPressed: _generating ? null : _generate,
          style: ElevatedButton.styleFrom(
            padding: const EdgeInsets.symmetric(vertical: 16),
          ),
          child: _generating
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(
                      height: 18,
                      width: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 10),
                    Text(text.t('migration_export_generating')),
                  ],
                )
              : Text(text.t(_expired
                  ? 'migration_export_regenerate'
                  : 'migration_export_generate')),
        ),
    ];
  }

  List<Widget> _buildCodeStep(ThemeData theme, AppText text) {
    final pin = _pin ?? '';
    final pinDisplay = pin.length == 6
        ? '${pin.substring(0, 3)} ${pin.substring(3)}'
        : pin;
    return [
      Text(
        text.t('migration_export_scan_hint'),
        textAlign: TextAlign.center,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      const SizedBox(height: 16),
      // 二维码固定白底黑码，任何皮肤下都能被扫
      Container(
        color: Colors.white,
        padding: const EdgeInsets.all(12),
        child: AspectRatio(
          aspectRatio: 1,
          child: QrImageView.withQr(
            qr: _qr!,
            backgroundColor: Colors.white,
            padding: EdgeInsets.zero,
          ),
        ),
      ),
      const SizedBox(height: 16),
      Text(
        text.t('migration_export_pin_label'),
        textAlign: TextAlign.center,
        style: theme.textTheme.bodySmall,
      ),
      SelectionContainer.disabled(
        child: Text(
          pinDisplay,
          textAlign: TextAlign.center,
          style: theme.textTheme.displaySmall?.copyWith(
            fontWeight: FontWeight.w700,
            letterSpacing: 6,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
      const SizedBox(height: 8),
      Text(
        text
            .t('migration_export_countdown')
            .replaceAll('{seconds}', '$_secondsLeft'),
        textAlign: TextAlign.center,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      const SizedBox(height: 16),
      _noticeBox(theme, text.t('migration_export_after_notice')),
      const SizedBox(height: 12),
      TextButton(
        onPressed: _expire,
        child: Text(text.t('migration_export_cancel_code')),
      ),
    ];
  }

  Widget _groupLine(ThemeData theme, String name, String reason,
      {bool error = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(error ? Icons.error_outline : Icons.info_outline,
              size: 16,
              color: error
                  ? theme.colorScheme.error
                  : theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 6),
          Expanded(
            child: Text.rich(
              TextSpan(children: [
                TextSpan(
                    text: name,
                    style: const TextStyle(fontWeight: FontWeight.w600)),
                TextSpan(text: ' · $reason'),
              ]),
              style: theme.textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }

  Widget _noticeBox(ThemeData theme, String message, {bool error = false}) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: error
            ? theme.colorScheme.errorContainer
            : theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        message,
        style: TextStyle(
          color: error
              ? theme.colorScheme.onErrorContainer
              : theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
