import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../../../providers/contact_key_provider.dart';
import '../../../platform/desktop_caps.dart';
import '../../../services/contact_key_service.dart';
import '../../../services/e2ee/e2ee_exceptions.dart';
import '../../../services/e2ee/identity_key_record.dart';
import '../../../services/e2ee/safety_number.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../../contact_key_text.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
import '../../widgets/sonar/sonar_support.dart';
import 'safety_scan_screen.dart';

String _computeDigits((SafetyParty, SafetyParty) parties) =>
    computeSafetyNumber(parties.$1, parties.$2);

/// 界面上正在显示的内容。确认和标记只能用这里面的公钥，不能重新去读记录。
class _Shown {
  final ContactKeyState state;

  /// 正在显示安全码的那把公钥：有待确认的变更时是新公钥，否则是当前钥。
  final IdentityPublicKey? key;
  final SafetyParty? me;
  final SafetyParty? contact;
  final String? digits;

  /// 与另一台设备冲突时，本机当前钥和它的安全码；[key] 是另一台设备的那把。
  final IdentityPublicKey? localKey;
  final String? localDigits;

  const _Shown(this.state,
      {this.key,
      this.me,
      this.contact,
      this.digits,
      this.localKey,
      this.localDigits});
}

/// 联系人的安全码：60 位数字、二维码、扫码比对、标记已验证，以及公钥变更的确认。
///
/// 从聊天页顶栏和好友列表的菜单进入。
class ContactSecurityScreen extends ConsumerStatefulWidget {
  final int contactId;
  final String contactName;

  const ContactSecurityScreen({
    super.key,
    required this.contactId,
    required this.contactName,
  });

  @override
  ConsumerState<ContactSecurityScreen> createState() =>
      _ContactSecurityScreenState();
}

class _ContactSecurityScreenState extends ConsumerState<ContactSecurityScreen> {
  final SignalProtocolService _signal = SignalProtocolService();
  ContactKeyService get _keys => _signal.contactKeys;

  _Shown? _shown;
  bool _busy = false;
  bool _offline = false;

  /// 要显示的公钥和屏幕上的已经不是同一把：数字和按钮都收起来，等用户点「重新核对」。
  bool _stale = false;
  int _generation = 0;

  AppText get _text => AppText(ref.read(appLanguageProvider));
  String _named(String key) =>
      _text.t(key).replaceAll('{name}', widget.contactName);

  @override
  void initState() {
    super.initState();
    _signal.identityMismatchNotifier.addListener(_show);
    _refresh();
  }

  @override
  void dispose() {
    _signal.identityMismatchNotifier.removeListener(_show);
    super.dispose();
  }

  /// 先显示本机记录，再向服务器核对一次。
  Future<void> _refresh() async {
    setState(() => _busy = true);
    try {
      await _show();
      if (!_keys.stateOf(widget.contactId).unreadable) {
        await _keys.refresh(widget.contactId);
      }
      _offline = false;
    } catch (_) {
      _offline = true;
    }
    await _show();
    if (mounted) setState(() => _busy = false);
  }

  /// 按本机记录重新算出要显示的内容。只用记录里的公钥和本机公钥，不用服务器现取的。
  ///
  /// 屏幕上已有一把公钥、现在要显示的不是同一把时，不换内容，只标记 [_stale]。
  Future<void> _show() async {
    if (!mounted) return;
    final generation = ++_generation;
    final state = _keys.stateOf(widget.contactId);
    if (_signal.identityReadOnly) {
      // 本机的钥不是账号当前的钥，算出来的安全码和对方手机上的对不上
      setState(() {
        _shown = _Shown(state);
        _stale = false;
      });
      return;
    }
    if (_stale) return;
    final key = state.record?.pending ?? state.record?.current;
    final onScreen = _shown?.key;
    if (onScreen != null && key != onScreen) {
      setState(() => _stale = true);
      return;
    }
    var shown = _Shown(state);
    if (key != null) {
      try {
        final myKey = await _keys.myPublicKey();
        final me = SafetyParty(
            userId: _signal.currentUserId!, publicKey: myKey.bytes);
        final contact =
            SafetyParty(userId: widget.contactId, publicKey: key.bytes);
        final localKey =
            state.conflictsWithOtherDevice ? state.record!.current : null;
        shown = _Shown(
          state,
          key: key,
          me: me,
          contact: contact,
          digits: await compute(_computeDigits, (me, contact)),
          localKey: localKey,
          localDigits: localKey == null
              ? null
              : await compute(_computeDigits, (
                  me,
                  SafetyParty(
                      userId: widget.contactId, publicKey: localKey.bytes)
                )),
        );
      } catch (_) {
        // 算不出安全码时只显示状态，不给确认和标记的按钮
      }
    }
    if (!mounted || generation != _generation) return;
    setState(() => _shown = shown);
  }

  /// 用户看到提示后，主动换成现在的公钥。
  void _recheck() {
    setState(() {
      _stale = false;
      _shown = null;
    });
    _show();
  }

  Future<void> _run(Future<void> Function() action, String doneText) async {
    // 询问或扫码期间公钥可能变了
    if (_busy || _stale) return;
    setState(() => _busy = true);
    String message;
    try {
      _signal.ensureIdentityWritable();
      await action();
      message = doneText;
    } on IdentityKeyMismatchException {
      _stale = true;
      message = '';
    } on IdentityReadOnlyException catch (e) {
      message = e.toString();
    } catch (_) {
      message = _text.t('safety_failed');
    }
    await _show();
    if (!mounted) return;
    setState(() => _busy = false);
    if (message.isNotEmpty) showSnackBar(context, message);
  }

  Future<bool> _ask(String title, String body) async =>
      await showConfirmDialog(
        context,
        title,
        body,
        confirmText: _text.t('confirm'),
        cancelText: _text.t('cancel'),
      ) ==
      true;

  Future<void> _confirmChange(IdentityPublicKey shownKey) async {
    if (!await _ask(_text.t('safety_confirm_change'),
        _named('safety_confirm_change_body'))) {
      return;
    }
    await _run(
        () => _keys.confirmChange(widget.contactId, shownKey: shownKey),
        _text.t('safety_confirmed'));
  }

  Future<void> _keepLocal(
      IdentityPublicKey localKey, IdentityPublicKey rejectedKey) async {
    if (!await _ask(
        _text.t('md_record_keep_local'), _named('md_record_keep_local_body'))) {
      return;
    }
    await _run(
        () => _keys.keepCurrentKey(widget.contactId,
            shownKey: localKey, rejectedKey: rejectedKey),
        _text.t('md_record_kept'));
  }

  Future<void> _markVerified(IdentityPublicKey shownKey) async {
    if (!await _ask(
        _text.t('safety_mark_verified'), _text.t('safety_mark_confirm'))) {
      return;
    }
    await _run(
        () => _keys.markVerified(widget.contactId, verifiedKey: shownKey),
        _text.t('safety_mark_done'));
  }

  Future<void> _dismissChangeSeen(IdentityPublicKey shownKey) => _run(
      () => _keys.dismissChangeSeen(widget.contactId, shownKey: shownKey), '');

  Future<void> _scan(_Shown shown) async {
    final raw = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const SafetyScanScreen()),
    );
    if (raw == null || !mounted || _stale) return;
    final SafetyQrResult result;
    try {
      result = compareSafetyQr(raw, shown.me!, shown.contact!);
    } on E2eeException {
      showSnackBar(context, _text.t('safety_scan_invalid'));
      return;
    }
    switch (result) {
      case SafetyQrResult.match:
        await _run(
            () => _keys.markVerified(widget.contactId, verifiedKey: shown.key!),
            _text.t('safety_scan_match'));
      case SafetyQrResult.differentUsers:
        showSnackBar(context, _named('safety_scan_wrong_person'));
      case SafetyQrResult.keyMismatch:
        showErrorDialog(context, _text.t('safety_scan_mismatch_title'),
            _text.t('safety_scan_mismatch'));
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(contactKeyStateProvider(widget.contactId),
        (_, __) => _show());
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));
    final shown = _shown;

    return Scaffold(
      backgroundColor: SettingsColors.background(context),
      appBar: SettingsAppBar(title: text.t('safety_title')),
      body: shown == null
          ? const Center(child: CircularProgressIndicator())
          : SettingsPanel(
              children: _signal.identityReadOnly
                  ? _buildNotice(text, 'safety_read_only')
                  : _stale
                      ? _buildNotice(text, 'safety_changed_again',
                          action: SettingsPrimaryButton(
                            label: text.t('safety_recheck'),
                            onPressed: _recheck,
                          ))
                      : _buildContent(theme, text, shown),
            ),
    );
  }

  /// 不能显示安全码时的整页说明。
  List<Widget> _buildNotice(AppText text, String body, {Widget? action}) => [
        SettingsHero(
          icon: Icons.gpp_maybe_rounded,
          color: SettingsIconColors.danger,
          title: widget.contactName,
        ),
        SettingsTextCard(text.t(body)),
        if (action != null) ...[const SizedBox(height: 22), action],
      ];

  List<Widget> _buildContent(ThemeData theme, AppText text, _Shown shown) {
    final status = shown.state.status;
    final colors = theme.colorScheme;
    // 图标和颜色只看记录的状态
    final (icon, color, statusColor, body) = switch (status) {
      ContactKeyStatus.verified => (
          Icons.verified_user_rounded,
          SettingsIconColors.green,
          colors.primary,
          'safety_verified_body'
        ),
      ContactKeyStatus.changed => (
          Icons.gpp_maybe_rounded,
          SettingsIconColors.danger,
          colors.error,
          shown.state.conflictsWithOtherDevice
              ? 'md_record_conflict'
              : 'safety_changed_body'
        ),
      ContactKeyStatus.unreadable => (
          Icons.gpp_bad_rounded,
          SettingsIconColors.danger,
          colors.error,
          'safety_unreadable_body'
        ),
      ContactKeyStatus.unverified => (
          Icons.shield_rounded,
          SettingsIconColors.grey,
          colors.onSurfaceVariant,
          'safety_unverified_body'
        ),
      ContactKeyStatus.unknown => (
          Icons.shield_rounded,
          SettingsIconColors.grey,
          colors.onSurfaceVariant,
          'safety_unknown_body'
        ),
    };
    final hint =
        TextStyle(
            fontSize: DesktopLayout.enabled ? TgMac.text : 15,
            height: 1.5,
            color: colors.onSurface);
    final key = shown.key;
    final digits = shown.digits;

    return [
      SettingsHero(
        icon: icon,
        color: color,
        title: widget.contactName,
        subtitle: contactKeyStatusText(status, text),
        subtitleColor: statusColor,
      ),
      SettingsCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(text.t(body).replaceAll('{name}', widget.contactName),
                style: hint),
            if ((status == ContactKeyStatus.unverified ||
                    status == ContactKeyStatus.verified) &&
                shown.state.record!.changeSeen) ...[
              const SizedBox(height: 10),
              Text(text.t('safety_change_seen'),
                  style: hint.copyWith(color: colors.error)),
              // 未验证的要核对安全码才能清除
              if (status == ContactKeyStatus.verified && key != null)
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton(
                    onPressed: _busy ? null : () => _dismissChangeSeen(key),
                    child: Text(text.t('safety_change_dismiss')),
                  ),
                ),
            ],
            if (shown.localKey != null) ...[
              const SizedBox(height: 10),
              Text(_named('md_record_conflict_choose'), style: hint),
            ],
            if (_offline && key != null) ...[
              const SizedBox(height: 10),
              Text(text.t('safety_offline'),
                  style: hint.copyWith(color: colors.onSurfaceVariant)),
            ],
          ],
        ),
      ),
      const SizedBox(height: 22),
      if (digits != null) ...[
        if (shown.localKey != null) _cardLabel(text.t('md_record_other_key')),
        SettingsCard(child: _SafetyDigits(digits)),
        const SizedBox(height: 14),
      ],
      if (_busy)
        const Padding(
          padding: EdgeInsets.only(bottom: 14),
          child: Center(
            child: SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
        ),
      ...switch (status) {
        ContactKeyStatus.changed => [
            if (digits != null)
              SettingsPrimaryButton(
                label: text.t(shown.localKey != null
                    ? 'md_record_use_other'
                    : 'safety_confirm_change'),
                onPressed: _busy ? null : () => _confirmChange(key!),
              ),
            if (shown.localDigits != null) ...[
              const SizedBox(height: 28),
              _cardLabel(text.t('md_record_local_key')),
              SettingsCard(child: _SafetyDigits(shown.localDigits!)),
              const SizedBox(height: 14),
              SettingsPrimaryButton(
                label: text.t('md_record_keep_local'),
                onPressed:
                    _busy ? null : () => _keepLocal(shown.localKey!, key!),
              ),
            ],
          ],
        ContactKeyStatus.unreadable => [
            SettingsPrimaryButton(
              label: text.t('safety_rebuild'),
              onPressed: _busy
                  ? null
                  : () => _run(
                      () => _keys.rebuildUnreadableRecord(widget.contactId),
                      ''),
            ),
          ],
        ContactKeyStatus.unknown => [
            SettingsSecondaryButton(
              label: text.t('retry'),
              onPressed: _busy ? null : _refresh,
            ),
          ],
        ContactKeyStatus.verified || ContactKeyStatus.unverified => [
            if (digits != null) ...[
              if (status == ContactKeyStatus.unverified) ...[
                SettingsPrimaryButton(
                  label: text.t('safety_mark_verified'),
                  onPressed: _busy ? null : () => _markVerified(key!),
                ),
                const SizedBox(height: 10),
              ],
              if (DesktopCaps.scan)
                SettingsSecondaryButton(
                  icon: Icons.qr_code_scanner_rounded,
                  label: text.t('safety_scan'),
                  onPressed: _busy ? null : () => _scan(shown),
                ),
              const SizedBox(height: 22),
              // 二维码固定白底黑码，任何皮肤下都能被扫
              Center(
                child: Container(
                  width: 220,
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(24),
                  ),
                  child: QrImageView(
                    data: encodeSafetyQr(shown.me!, shown.contact!),
                    backgroundColor: Colors.white,
                    padding: EdgeInsets.zero,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                text
                    .t('safety_qr_hint')
                    .replaceAll('{name}', widget.contactName),
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: 13,
                    height: 1.35,
                    color: colors.onSurfaceVariant),
              ),
            ],
          ],
      },
    ];
  }

  /// 卡片上方的小标题，与 [SettingsGroup] 的一致。
  Widget _cardLabel(String label) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 7),
        child: Text(label,
            style: TextStyle(
                fontSize: 13,
                color: Theme.of(context).colorScheme.onSurfaceVariant)),
      );
}

/// 60 位数字，每 5 位一组，3 列 4 行，方便逐组对照。
class _SafetyDigits extends StatelessWidget {
  final String digits;

  const _SafetyDigits(this.digits);

  @override
  Widget build(BuildContext context) {
    final groups = formatSafetyNumber(digits).split(' ');
    final style = Theme.of(context).textTheme.titleLarge?.copyWith(
      // 要逐组念给对方对照，比正文大
      fontSize: DesktopLayout.enabled ? 18 : null,
      fontWeight: DesktopLayout.enabled ? FontWeight.w400 : null,
      fontFamily: isSonarSkin(context) ? kSonarMono : null,
      letterSpacing: 1.5,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Column(
      children: [
        for (var row = 0; row < groups.length; row += 3)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                for (final group in groups.skip(row).take(3))
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(group, style: style),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
