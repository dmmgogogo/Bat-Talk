// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import '../../../models/group_model.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../providers/message_provider.dart' show syncCoordinatorProvider;
import '../../../services/group_inviter.dart';
import '../../../services/group_key_selfwrap_service.dart';
import '../../../services/group_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../../contact_key_text.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart' show kSettingsContentWidth;
import '../../widgets/tg/friend_picker.dart';
import '../../widgets/tg/tg_sheet.dart';
import '../../widgets/tg/tg_widgets.dart';

/// 新建群组：先选人，再填群名、头像、简介。两步在同一个页面里切换。
class CreateGroupScreen extends ConsumerStatefulWidget {
  const CreateGroupScreen({super.key});

  @override
  ConsumerState<CreateGroupScreen> createState() => _CreateGroupScreenState();
}

class _CreateGroupScreenState extends ConsumerState<CreateGroupScreen> {
  final _groupNameController = TextEditingController();
  final _descriptionController = TextEditingController();
  final _descriptionFocus = FocusNode();
  XFile? _selectedAvatar;
  final Set<int> _selected = {};

  /// 第二步：填群名。
  bool _naming = false;
  String? _nameError;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void dispose() {
    _groupNameController.dispose();
    _descriptionController.dispose();
    _descriptionFocus.dispose();
    super.dispose();
  }

  Future<void> _pickGroupAvatar() async {
    final picker = ImagePicker();
    final picked = await picker.pickImage(
      source: ImageSource.gallery,
      maxWidth: 800,
      imageQuality: 85,
    );
    if (picked != null && mounted) {
      setState(() => _selectedAvatar = picked);
    }
  }

  void _toggle(int userId) {
    if (_selected.contains(userId)) {
      setState(() => _selected.remove(userId));
    } else if (_selected.length + 1 >= groupMaxMembers) {
      // 自己占一个名额
      showSnackBar(context,
          _text.t('group_full').replaceAll('{max}', '$groupMaxMembers'));
    } else {
      setState(() => _selected.add(userId));
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    pruneSelection(ref, _selected);
    return PopScope(
      // 第二步按返回是回到选人
      canPop: !_naming,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _naming = false);
      },
      child: Scaffold(
        backgroundColor: _naming
            ? TgColors.of(context).grouped
            : TgColors.of(context).sheet,
        body: Column(children: [
          TgHeader(
            title: _text.t('new_group'),
            subtitle: _naming ? null : '${_selected.length}/$groupMaxMembers',
            leading: TgButton(
              icon: Icons.arrow_back_ios_new_rounded,
              iconSize: 20,
              tooltip: MaterialLocalizations.of(context).backButtonTooltip,
              onPressed: () => backInTgSheet(context),
            ),
            // 不选人也能建，之后再邀请
            trailing: _naming
                ? DesktopLayout.enabled
                    ? null // 电脑上按钮在下面
                    : TgButton(
                    label: _text.t('group_create_action'),
                    onPressed: _createGroup)
                : TgButton(
                    label: _text.t('next_step'),
                    onPressed: () => setState(() => _naming = true)),
          ),
          // 选人页一直留着，返回时搜索和位置都在
          Expanded(
            child: IndexedStack(
              index: _naming ? 1 : 0,
              sizing: StackFit.expand,
              children: [
                ExcludeFocus(
                  excluding: _naming,
                  child: FriendsLoader(
                    value: ref.watch(friendListProvider),
                    onRetry: () =>
                        ref.read(friendListProvider.notifier).loadFriends(),
                    emptyText: _text.t('no_friends_to_invite'),
                    builder: (friends) => FriendPicker(
                      friends: friends,
                      selected: _selected,
                      onToggle: _toggle,
                    ),
                  ),
                ),
                if (_naming) _nameStep() else const SizedBox(),
              ],
            ),
          ),
        ]),
      ),
    );
  }

  Widget _nameStep() {
    final cs = Theme.of(context).colorScheme;
    final avatar = _selectedAvatar;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(Tg.side, 20, Tg.side, 24),
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: kSettingsContentWidth),
          child: Column(children: [
            Semantics(
              button: true,
              label: _text.t('group_avatar'),
              child: GestureDetector(
                onTap: _pickGroupAvatar,
                child: CircleAvatar(
                  radius: 46,
                  backgroundColor: cs.primary.withValues(alpha: 0.12),
                  backgroundImage:
                      avatar != null ? FileImage(File(avatar.path)) : null,
                  child: avatar == null
                      ? Icon(Icons.add_a_photo_outlined,
                          size: 36, color: cs.primary)
                      : null,
                ),
              ),
            ),
            const SizedBox(height: Tg.cardGap),
            TgCard(children: [
              TgFieldRow(
                controller: _groupNameController,
                hint: _text.t('create_group_name_hint'),
                autofocus: true,
                nextFocus: _descriptionFocus,
                error: _nameError,
                maxLength: 100,
                onChanged: (_) {
                  if (_nameError != null) setState(() => _nameError = null);
                },
              ),
              TgFieldRow(
                controller: _descriptionController,
                focusNode: _descriptionFocus,
                hint: _text.t('group_desc_hint'),
                maxLines: 3,
                maxLength: 500,
                onSubmitted: _createGroup,
              ),
            ]),
            if (DesktopLayout.enabled) ...[
              const SizedBox(height: 20),
              SettingsPrimaryButton(
                label: _text.t('group_create_action'),
                pill: true,
                onPressed: _createGroup,
              ),
            ],
          ]),
        ),
      ),
    );
  }

  /// 创建群组
  Future<void> _createGroup() async {
    final text = _text;
    if (_groupNameController.text.trim().isEmpty) {
      setState(() => _nameError = text.t('group_name_required'));
      return;
    }

    // 等待期间页面可能被换掉，要用的先取好
    final invited = {..._selected};
    final groups = ref.read(groupServiceProvider);
    final sync = ref.read(syncCoordinatorProvider);
    final closeLoading =
        showLoadingDialog(context, message: text.t('group_creating'));
    try {
      // 先判断再建群：下面生成群密钥失败不会报错，会建出没有密钥的群
      SignalProtocolService().ensureIdentityWritable();
      final selfWrap =
          GroupKeySelfWrapService(groups: groups);
      final groupId = await ref.read(groupListProvider.notifier).createGroup(
            groupName: _groupNameController.text.trim(),
            description: _descriptionController.text.trim().isNotEmpty
                ? _descriptionController.text.trim()
                : null,
          );

      bool avatarUploadFailed = false;
      if (mounted && _selectedAvatar != null) {
        try {
          final avatarUrl = await GroupService().uploadGroupAvatar(groupId, _selectedAvatar!);
          await GroupService().updateGroup(groupId: groupId, avatar: avatarUrl);
          ref.read(groupListProvider.notifier).refresh();
        } catch (e) {
          debugPrint('群头像上传失败（群组已创建）: $e');
          avatarUploadFailed = true;
        }
      }

      // 生成群密钥并保存到本地
      var hasKey = false;
      try {
        final crypto = SignalProtocolService();
        await selfWrap.markCreated(groupId);
        final groupKey = await crypto.generateGroupKey();
        const keyVersion = 1;
        await crypto.saveGroupKey(groupId, groupKey, keyVersion);
        hasKey = true;
        // 不等结果：失败了启动和重连时会重试
        unawaited(selfWrap.uploadCreated(groupId));
      } catch (e) {
        debugPrint('群密钥生成失败（不影响群组创建）: $e');
      }

      // 群已经建好，下面失败只提示，不能报「创建失败」。没有密钥就不邀请，进来也看不了消息
      Object? inviteError;
      var withoutKey = 0;
      if (invited.isNotEmpty && hasKey) {
        try {
          withoutKey = await inviteWithGroupKey(groups,
              groupId: groupId, memberIds: invited, onInvited: () {
            if (mounted) sync.requestGroupList();
          });
        } catch (e) {
          debugPrint('建群后邀请好友失败: $e');
          inviteError = e;
        }
      }

      closeLoading();
      if (mounted) {
        final root = Navigator.of(context, rootNavigator: true);
        if (!hasKey || inviteError != null) {
          // 要让用户看清楚，用弹窗。先关掉本页，再在根导航上弹
          closeTgSheet(context);
          showErrorDialog(
            root.context,
            text.t(hasKey ? 'invite_failed' : 'group_no_key_title'),
            hasKey
                ? '${text.t('group_created_no_invite')}\n\n'
                    '${sendErrorText(inviteError!, text)}'
                : text.t('group_no_key_body'),
          );
          return;
        }
        showSnackBar(
          context,
          withoutKey > 0
                  ? text
                      .t('group_key_partial')
                      .replaceAll('{count}', '$withoutKey')
                  : text.t(avatarUploadFailed
                      ? 'group_created_no_avatar'
                      : 'group_created'),
          kind: withoutKey > 0 || avatarUploadFailed
              ? ToastKind.info
              : ToastKind.success,
        );
        closeTgSheet(context);
      }
    } catch (e) {
      closeLoading();
      if (mounted) {
        showErrorDialog(
            context, text.t('group_create_failed'), e.toString());
      }
    }
  }
}
