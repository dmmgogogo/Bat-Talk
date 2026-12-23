import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import '../../platform/desktop_caps.dart';
import '../../services/local_store.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../theme/app_skin.dart';
import '../widgets/centered_scroll.dart';

/// 启动时取不到本地数据的主钥，由 main.dart 单独 runApp（方案 3.1）。
///
/// 此时没有打开任何 box，这一页不能读 Hive：语言跟随系统，不用用户选的皮肤。
/// 不在这里生成新钥，也不会自动清除数据。
class LocalStoreErrorScreen extends StatelessWidget {
  const LocalStoreErrorScreen({
    super.key,
    required this.onRetry,
    required this.onWipe,
    this.keyLost = false,
  });

  /// 见 [LocalStoreUnavailable.keyLost]。为 false 时不给「清除」：密钥多半还在，只是暂时读不到。
  final bool keyLost;

  /// 重新取主钥并启动应用。成功后本页被应用替换，仍然取不到就抛异常。
  final Future<void> Function() onRetry;

  /// 删除本机全部数据，用户二次确认之后才调用。没删干净就抛异常。
  final Future<void> Function() onWipe;

  @override
  Widget build(BuildContext context) {
    final code = PlatformDispatcher.instance.locale.languageCode;
    final language = AppLanguage.values
        .firstWhere((l) => l.code == code, orElse: () => AppLanguage.en);
    return MaterialApp(
      title: 'Bat Talk',
      debugShowCheckedModeBanner: false,
      theme: AppSkin.classicBlueTheme(),
      darkTheme: AppSkin.classicNightTheme(),
      locale: Locale(language.code),
      supportedLocales: [for (final l in AppLanguage.values) Locale(l.code)],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: _ErrorBody(
          text: AppText(language),
          keyLost: keyLost,
          onRetry: onRetry,
          onWipe: onWipe),
    );
  }
}

class _ErrorBody extends StatefulWidget {
  const _ErrorBody({
    required this.text,
    required this.keyLost,
    required this.onRetry,
    required this.onWipe,
  });

  final AppText text;
  final bool keyLost;
  final Future<void> Function() onRetry;
  final Future<void> Function() onWipe;

  @override
  State<_ErrorBody> createState() => _ErrorBodyState();
}

class _ErrorBodyState extends State<_ErrorBody> {
  bool _busy = false;
  String? _failure;
  late bool _keyLost = widget.keyLost;

  AppText get _text => widget.text;

  /// 依次执行 [steps]，某一步失败就停下并显示它对应的文案。
  Future<void> _run(
      List<(Future<void> Function() action, String failureKey)> steps) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failure = null;
    });
    String? failure;
    var keyLost = _keyLost;
    for (final (action, failureKey) in steps) {
      try {
        await action();
      } catch (e) {
        // main.dart 的 Zone 会把它写进日志缓冲区
        debugPrint('[LocalStore] $failureKey: $e');
        failure = _text.t(failureKey);
        if (action == widget.onRetry) {
          keyLost = e is LocalStoreUnavailable && e.keyLost;
        }
        break;
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _failure = failure;
      _keyLost = keyLost;
    });
  }

  Future<void> _retry() => _run([(widget.onRetry, 'local_store_retry_failed')]);

  Future<void> _wipe() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(_text.t('local_store_wipe')),
        content: Text(_text.t('local_store_wipe_confirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(_text.t('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error),
            child: Text(_text.t('local_store_wipe_action')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run([
      (widget.onWipe, 'local_store_wipe_failed'),
      (widget.onRetry, 'local_store_retry_failed'),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final failure = _failure;
    return Scaffold(
      body: SafeArea(
        child: CenteredScroll(
          padding: const EdgeInsets.all(24),
          maxWidth: DesktopLayout.enabled ? 360 : 420,
          child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(Icons.lock_outline,
                      size: DesktopLayout.enabled ? 36 : 48, color: theme.colorScheme.primary),
                  const SizedBox(height: 16),
                  Text(
                    _text.t('local_store_error_title'),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _text.t(_keyLost
                        ? 'local_store_lost_body'
                        : 'local_store_error_body'),
                    style: theme.textTheme.bodyMedium,
                  ),
                  if (failure != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      failure,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ],
                  const SizedBox(height: 24),
                  FilledButton(
                    onPressed: _busy ? null : _retry,
                    child: Text(_text.t('retry')),
                  ),
                  if (_keyLost) ...[
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: _busy ? null : _wipe,
                      style: TextButton.styleFrom(
                          foregroundColor: theme.colorScheme.error),
                      child: Text(_text.t('local_store_wipe')),
                    ),
                  ],
                ],
          ),
        ),
      ),
    );
  }
}
