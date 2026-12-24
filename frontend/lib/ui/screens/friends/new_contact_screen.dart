// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../platform/desktop_caps.dart';
import '../../../providers/friend_provider.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/tg/tg_sheet.dart';
import '../../widgets/tg/tg_widgets.dart';

/// 弹出「新联系人」。[onSent] 在好友请求发送成功后调用。
void showNewContact(BuildContext context, {VoidCallback? onSent}) =>
    showTgSheet<void>(context, (_) => NewContactScreen(onSent: onSent),
        compact: true);

/// 解析后端错误为友好文案
String _friendlyError(String raw, AppText text) {
  final msg = raw.replaceFirst('Exception: ', '');
  if (msg.contains('不能添加自己')) return text.t('friends_err_self');
  if (msg.contains('用户不存在')) return text.t('friends_err_not_found');
  if (msg.contains('已经是好友') || msg.contains('already')) {
    return text.t('friends_err_already');
  }
  if (msg.contains('请提供用户名')) return text.t('friends_err_username');
  if (msg.contains('发送好友请求失败')) {
    return text.t('friends_err_failed');
  }
  return msg;
}

/// 新联系人：填对方的用户名和验证消息，发好友请求。
/// 服务端只能按用户名找人，没有按手机号查找的接口，所以没有号码那一栏。
class NewContactScreen extends ConsumerStatefulWidget {
  const NewContactScreen({super.key, this.onSent});

  final VoidCallback? onSent;

  @override
  ConsumerState<NewContactScreen> createState() => _NewContactScreenState();
}

class _NewContactScreenState extends ConsumerState<NewContactScreen> {
  final _username = TextEditingController();
  final _message = TextEditingController();
  final _messageFocus = FocusNode();
  String? _error;
  bool _sending = false;

  @override
  void dispose() {
    _username.dispose();
    _message.dispose();
    _messageFocus.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    if (_sending) return;
    final text = AppText(ref.read(appLanguageProvider));
    final username = _username.text.trim();
    if (username.isEmpty) {
      setState(() => _error = text.t('friends_err_username'));
      return;
    }
    setState(() {
      _error = null;
      _sending = true;
    });
    final message = _message.text.trim();
    try {
      await ref.read(friendListProvider.notifier).sendRequestByUsername(
            username,
            message: message.isEmpty ? null : message,
          );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = _friendlyError(e.toString(), text);
        _sending = false;
      });
      return;
    }
    if (!mounted) return;
    showSnackBar(context, text.t('friends_sent'), kind: ToastKind.success);
    closeTgSheet(context);
    widget.onSent?.call();
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final ready = _username.text.trim().isNotEmpty;
    final close = TgButton(
      icon: Icons.close_rounded,
      iconSize: 29,
      tooltip: text.t('close'),
      onPressed: () => backInTgSheet(context),
    );
    final username = TgFieldRow(
      controller: _username,
      hint: text.t('friends_username_hint'),
      autofocus: true,
      enabled: !_sending,
      nextFocus: _messageFocus,
      error: _error,
      onChanged: (_) => setState(() => _error = null),
    );
    final message = TgFieldRow(
      controller: _message,
      focusNode: _messageFocus,
      hint: text.t('friends_verify_message'),
      enabled: !_sending,
      maxLines: 3,
      maxLength: 200,
      onSubmitted: _send,
    );
    if (DesktopLayout.enabled) {
      // 照 Mac 版 Telegram：小卡片，按钮在下面
      return ColoredBox(
        color: TgColors.of(context).grouped,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          TgHeader(title: text.t('new_contact'), leading: close),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
            child: Column(children: [
              TgCard(children: [username, message]),
              const SizedBox(height: 20),
              SettingsPrimaryButton(
                label: text.t('friends_add_title'),
                loading: _sending,
                pill: true,
                onPressed: ready ? _send : null,
              ),
            ]),
          ),
        ]),
      );
    }
    return Scaffold(
      backgroundColor: TgColors.of(context).grouped,
      body: Column(children: [
        TgHeader(
          title: text.t('new_contact'),
          sheetTop: Tg.sheetFormHeaderTop,
          leading: close,
          trailing: TgButton(
            icon: Icons.check_rounded,
            iconSize: 28,
            filled: true,
            loading: _sending,
            tooltip: text.t('friends_send'),
            onPressed: ready ? _send : null,
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(Tg.side, 22.5, Tg.side, 24),
            child: Column(children: [
              TgCard(children: [username]),
              const SizedBox(height: Tg.cardGap),
              TgCard(children: [message]),
            ]),
          ),
        ),
      ]),
    );
  }
}
