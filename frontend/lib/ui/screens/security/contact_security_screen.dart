// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../providers/contact_key_provider.dart';
import '../../../platform/desktop_caps.dart';
import '../../../services/contact_key_service.dart';
import '../../../services/e2ee/e2ee_exceptions.dart';
import '../../../services/e2ee/identity_key_record.dart';
import '../../../services/e2ee/safety_number.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../call/phone_call.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
import 'safety_scan_screen.dart';
import 'safety_widgets.dart';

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
    if (refuseCameraInCall(context)) return;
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
    final text = AppText(ref.watch(appLanguageProvider));
    final shown = _shown;
    // 还没算出来、只读、查看期间密钥变了：都不显示状态
    final hidden = shown == null || _signal.identityReadOnly || _stale;

    return Scaffold(
      backgroundColor: SettingsColors.background(context),
      appBar: SettingsAppBar(title: text.t('safety_title')),
      body: LayoutBuilder(builder: (context, constraints) {
        final wide = constraints.maxWidth >= kSafetyWide;
        final compare = !hidden && _canCompare(shown);
        return SafetyPage(
          split: wide && (compare || (!hidden && shown.localDigits != null)),
          children: [
            SafetyHeader(
              contactId: widget.contactId,
              contactName: widget.contactName,
              status: hidden ? null : shown.state.status,
              warning: hidden && shown != null,
              text: text,
            ),
            if (shown == null)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 48),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_signal.identityReadOnly)
              _warning([text.t('safety_read_only')])
            else if (_stale) ...[
              _warning([text.t('safety_changed_again')]),
              const SizedBox(height: 16),
              SettingsPrimaryButton(
                label: text.t('safety_recheck'),
                onPressed: _recheck,
              ),
            ] else
              ..._buildContent(text, shown,
                  wide: wide, large: constraints.maxHeight >= 680),
          ],
        );
      }),
    );
  }

  /// 有安全码、又没有待处理的变更，才显示二维码和标记按钮。
  bool _canCompare(_Shown shown) =>
      shown.digits != null &&
      (shown.state.status == ContactKeyStatus.unverified ||
          shown.state.status == ContactKeyStatus.verified);

  List<Widget> _buildContent(AppText text, _Shown shown,
      {required bool wide, required bool large}) {
    final status = shown.state.status;
    final colors = Theme.of(context).colorScheme;
    final key = shown.key;
    final digits = shown.digits;
    const gap = SizedBox(height: 12);

    // 正在向服务器核对或保存。位置一直留着，转圈出现和消失时页面不跳
    final progress = SizedBox(
      height: DesktopLayout.enabled ? 22 : 30,
      child: _busy
          ? const Center(
              child: SizedBox.square(
                dimension: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          : null,
    );

    return [
      if ((status == ContactKeyStatus.unverified ||
              status == ContactKeyStatus.verified) &&
          shown.state.record!.changeSeen) ...[
        SafetyNotice(
          icon: Icons.warning_rounded,
          // 已经换回来了，比正在变更的红色轻一级
          color: TgChatColors.of(context).glassWarning,
          paragraphs: [text.t('safety_change_seen')],
          // 未验证的要核对安全码才能清除
          action: status == ContactKeyStatus.verified && key != null
              ? TextButton(
                  onPressed: _busy ? null : () => _dismissChangeSeen(key),
                  child: Text(text.t('safety_change_dismiss')),
                )
              : null,
        ),
        gap,
      ],
      if (_offline && key != null) ...[
        SafetyNotice(
          icon: Icons.cloud_off_rounded,
          color: colors.onSurfaceVariant,
          paragraphs: [text.t('safety_offline')],
        ),
        gap,
      ],
      ...switch (status) {
        ContactKeyStatus.changed => [
            _warning([
              _named(shown.state.conflictsWithOtherDevice
                  ? 'md_record_conflict'
                  : 'safety_changed_body'),
              if (shown.localKey != null) _named('md_record_conflict_choose'),
            ]),
            progress,
            if (digits != null)
              _choices(wide, [
                _choice(
                  label: shown.localKey != null
                      ? text.t('md_record_other_key')
                      : null,
                  digits: digits,
                  button: text.t(shown.localKey != null
                      ? 'md_record_use_other'
                      : 'safety_confirm_change'),
                  onPressed: _busy ? null : () => _confirmChange(key!),
                ),
                if (shown.localDigits != null)
                  _choice(
                    label: text.t('md_record_local_key'),
                    digits: shown.localDigits!,
                    button: text.t('md_record_keep_local'),
                    onPressed:
                        _busy ? null : () => _keepLocal(shown.localKey!, key!),
                  ),
              ]),
          ],
        ContactKeyStatus.unreadable => [
            SafetyNotice(
              icon: Icons.gpp_bad_rounded,
              color: colors.error,
              paragraphs: [_named('safety_unreadable_body')],
            ),
            progress,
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
            SettingsTextCard(text.t('safety_unknown_body')),
            progress,
            SettingsSecondaryButton(
              label: text.t('retry'),
              onPressed: _busy ? null : _refresh,
            ),
          ],
        ContactKeyStatus.verified || ContactKeyStatus.unverified => [
            if (!_canCompare(shown)) ...[
              SafetyCard(child: _intro(text, status)),
              progress,
            ] else ...[
              SafetyCompareCard(
                intro: _intro(text, status),
                qrData: encodeSafetyQr(shown.me!, shown.contact!),
                qrLabel: _named('safety_qr_label'),
                qrHint: text.t('safety_qr_hint'),
                digits: digits!,
                wide: wide,
                large: large && wide,
              ),
              progress,
              SafetyButtons(wide: wide, children: [
                if (DesktopCaps.scan)
                  if (status == ContactKeyStatus.unverified)
                    SettingsPrimaryButton(
                      label: text.t('safety_scan'),
                      onPressed: _busy ? null : () => _scan(shown),
                    )
                  else
                    SettingsSecondaryButton(
                      icon: Icons.qr_code_scanner_rounded,
                      label: text.t('safety_scan'),
                      onPressed: _busy ? null : () => _scan(shown),
                    ),
                if (status == ContactKeyStatus.unverified)
                  if (DesktopCaps.scan)
                    SettingsSecondaryButton(
                      label: text.t('safety_digits_match'),
                      onPressed: _busy ? null : () => _markVerified(key!),
                    )
                  else
                    SettingsPrimaryButton(
                      label: text.t('safety_digits_match'),
                      onPressed: _busy ? null : () => _markVerified(key!),
                    ),
              ]),
            ],
          ],
      },
    ];
  }

  /// 没验证过的告诉怎么核对，验证过的只说明已经验证。
  Widget _intro(AppText text, ContactKeyStatus status) {
    if (status != ContactKeyStatus.verified) return SafetySteps(text);
    return Text(_named('safety_verified_body'),
        textAlign: TextAlign.center,
        style: TextStyle(
            fontSize: DesktopLayout.enabled ? TgMac.text : 15,
            height: 1.45,
            color: Theme.of(context).colorScheme.onSurface));
  }

  Widget _warning(List<String> paragraphs) => SafetyNotice(
        icon: Icons.warning_rounded,
        color: Theme.of(context).colorScheme.error,
        paragraphs: paragraphs,
      );

  /// 变更时要核对的安全码。与另一台设备冲突时有两组，宽窗口左右并排。
  Widget _choices(bool wide, List<Widget> choices) =>
      wide && choices.length > 1
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final (i, choice) in choices.indexed) ...[
                  if (i > 0) const SizedBox(width: 12),
                  Expanded(child: choice),
                ],
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, choice) in choices.indexed) ...[
                  if (i > 0) const SizedBox(height: 16),
                  choice,
                ],
              ],
            );

  Widget _choice({
    required String? label,
    required String digits,
    required String button,
    required VoidCallback? onPressed,
  }) =>
      SafetyCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (label != null) ...[
              Text(label,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      fontSize: DesktopLayout.enabled ? TgMac.text : 15,
                      height: 1.4,
                      fontWeight: FontWeight.w600,
                      color: Theme.of(context).colorScheme.onSurface)),
              const SizedBox(height: 10),
            ],
            SafetyDigits(digits),
            const SizedBox(height: 14),
            SettingsPrimaryButton(label: button, onPressed: onPressed),
          ],
        ),
      );
}
