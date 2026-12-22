import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../services/key_migration/identity_key_gate.dart';
import '../../../services/key_migration/migration_flow.dart';
import '../../../services/pairing/pairing_codec.dart';
import '../../../services/pairing/pairing_receiver.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../auth/key_gate_screen.dart';
import '../auth/set_password_screen.dart';

/// 新设备一侧的授权页：显示二维码、输入配对码（规格 6.5 的 N）。
///
/// 从迁移询问页进入，此时本机没有身份钥。导入成功后自己离开闸门。
class PairingRequestScreen extends ConsumerStatefulWidget {
  const PairingRequestScreen({super.key, @visibleForTesting this.receiver});

  /// 测试里换成接了假服务器的。
  final PairingReceiver? receiver;

  @override
  ConsumerState<PairingRequestScreen> createState() =>
      _PairingRequestScreenState();
}

class _PairingRequestScreenState extends ConsumerState<PairingRequestScreen>
    with WidgetsBindingObserver {
  late final PairingReceiver _receiver = widget.receiver ?? PairingReceiver();
  final TextEditingController _codeController = TextEditingController();

  /// 输入的不是 6 位数字。
  bool _badFormat = false;

  /// 钥已写入，换正式会话时出错，可以重试。
  bool _finishFailed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _receiver.addListener(_onChanged);
    _receiver.start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _receiver.removeListener(_onChanged);
    _receiver.dispose();
    _codeController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // inactive 只是下拉通知中心、弹系统对话框，不算切后台
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _receiver.onBackground();
    } else if (state == AppLifecycleState.resumed) {
      _receiver.onForeground();
    }
  }

  void _onChanged() {
    if (!mounted) return;
    if (_receiver.stage != PairingReceiverStage.enterCode) {
      _codeController.clear();
      _badFormat = false;
    }
    setState(() {});
    if (_receiver.stage == PairingReceiverStage.imported) _finish();
  }

  Future<void> _submit() async {
    final accepted = await _receiver.submitCode(_codeController.text);
    if (mounted && !accepted) setState(() => _badFormat = true);
  }

  /// 换成正式会话，离开闸门。
  Future<void> _finish() async {
    if (_finishFailed) setState(() => _finishFailed = false);
    try {
      final result = await IdentityKeyGate().completeMigration();
      if (!mounted) return;
      // 其他结果是钥已写入、但还没换成正式会话
      if (result == KeyGateResult.ready) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(
                AppText(ref.read(appLanguageProvider)).t('md_pair_success'))));
      }
      await leaveKeyGate(context, result);
    } catch (_) {
      if (mounted) setState(() => _finishFailed = true);
    }
  }

  Future<void> _setPassword() async {
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => const SetPasswordScreen(isForced: false)));
    if (mounted) _receiver.start();
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final stage = _receiver.stage;

    return PopScope(
      // 写入期间不能离开；写完后只能从 _finish 离开
      canPop: stage != PairingReceiverStage.importing &&
          stage != PairingReceiverStage.imported,
      child: Scaffold(
        appBar: AppBar(title: Text(text.t('md_pair_title'))),
        body: PairingPanel(children: switch (stage) {
          PairingReceiverStage.creating ||
          PairingReceiverStage.verifying ||
          PairingReceiverStage.importing =>
            const [_Progress()],
          PairingReceiverStage.imported => _finishFailed
              ? [
                  KeyGateErrorBox(text.t('md_pair_failed')),
                  const SizedBox(height: 20),
                  _button(text.t('md_verify_retry'), _finish),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: () => logoutFromKeyGate(context, ref),
                    child: Text(text.t('logout')),
                  ),
                ]
              : const [_Progress()],
          PairingReceiverStage.showingCode => _buildQr(text),
          PairingReceiverStage.enterCode => _buildCode(text),
          PairingReceiverStage.failed => _buildFailed(text),
        }),
      ),
    );
  }

  List<Widget> _buildQr(AppText text) => [
        Text(text.t('md_pair_qr_hint'), textAlign: TextAlign.center),
        const SizedBox(height: 16),
        Container(
          color: Colors.white,
          padding: const EdgeInsets.all(12),
          child: AspectRatio(
            aspectRatio: 1,
            child: QrImageView.withQr(
              // 内容都在二维码的字母数字字符集里
              qr: buildMigrationQrCode(_receiver.qr!),
              backgroundColor: Colors.white,
              padding: EdgeInsets.zero,
            ),
          ),
        ),
        if (kDebugMode) ...[
          const SizedBox(height: 12),
          TextButton(
            onPressed: () =>
                Clipboard.setData(ClipboardData(text: _receiver.qr ?? '')),
            child: const Text('DEBUG_PAIR_COPY'),
          ),
        ],
      ];

  List<Widget> _buildCode(AppText text) {
    final theme = Theme.of(context);
    return [
      Text(text.t('md_pair_code_title'),
          textAlign: TextAlign.center, style: theme.textTheme.titleMedium),
      const SizedBox(height: 8),
      Text(text.t('md_pair_code_hint'), textAlign: TextAlign.center),
      const SizedBox(height: 16),
      TextField(
        controller: _codeController,
        autofocus: true,
        keyboardType: TextInputType.number,
        textAlign: TextAlign.center,
        maxLength: kPairingCodeLength,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        style: theme.textTheme.headlineSmall?.copyWith(letterSpacing: 8),
        decoration: InputDecoration(
          border: const OutlineInputBorder(),
          counterText: '',
          errorText: _badFormat ? text.t('md_pair_code_format') : null,
        ),
        onSubmitted: (_) => _submit(),
      ),
      const SizedBox(height: 20),
      _button(text.t('confirm'), _submit),
    ];
  }

  List<Widget> _buildFailed(AppText text) {
    final needPassword = _receiver.errorKey == 'md_pair_need_password';
    return [
      KeyGateErrorBox(text.t(_receiver.errorKey ?? 'md_pair_failed')),
      const SizedBox(height: 20),
      needPassword
          ? _button(text.t('set_password_action'), _setPassword)
          : _button(text.t('md_pair_restart'), _receiver.start),
    ];
  }

  Widget _button(String label, VoidCallback onPressed) => ElevatedButton(
        onPressed: onPressed,
        style: ElevatedButton.styleFrom(
            padding: const EdgeInsets.symmetric(vertical: 16)),
        child: Text(label),
      );
}

class _Progress extends StatelessWidget {
  const _Progress();

  @override
  Widget build(BuildContext context) => const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
}

/// 授权两端共用的居中面板。
class PairingPanel extends StatelessWidget {
  const PairingPanel({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => AppSkin.background(
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Container(
                constraints: const BoxConstraints(maxWidth: 460),
                padding: const EdgeInsets.all(22),
                decoration: AppSkin.panelDecoration(context),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: children,
                ),
              ),
            ),
          ),
        ),
      );
}
