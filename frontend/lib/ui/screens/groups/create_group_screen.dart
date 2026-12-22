import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import '../../../providers/group_provider.dart';
import '../../../services/group_key_selfwrap_service.dart';
import '../../../services/group_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../../../platform/desktop_caps.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';

class CreateGroupScreen extends ConsumerStatefulWidget {
  const CreateGroupScreen({super.key});

  @override
  ConsumerState<CreateGroupScreen> createState() => _CreateGroupScreenState();
}

class _CreateGroupScreenState extends ConsumerState<CreateGroupScreen> {
  final _formKey = GlobalKey<FormState>();
  final _groupNameController = TextEditingController();
  final _descriptionController = TextEditingController();
  XFile? _selectedAvatar;

  @override
  void dispose() {
    _groupNameController.dispose();
    _descriptionController.dispose();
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

  InputDecoration _decoration(String label) {
    final cs = Theme.of(context).colorScheme;
    return InputDecoration(
      labelText: label,
      labelStyle: TextStyle(
          fontSize: DesktopLayout.enabled ? 15 : 16,
          color: cs.onSurfaceVariant),
      errorStyle: TextStyle(fontSize: 13, color: cs.error),
      counterText: '',
      filled: false,
      border: InputBorder.none,
      enabledBorder: InputBorder.none,
      focusedBorder: InputBorder.none,
      errorBorder: InputBorder.none,
      focusedErrorBorder: InputBorder.none,
      contentPadding: const EdgeInsets.fromLTRB(16, 9, 16, 9),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final avatar = _selectedAvatar;
    final fieldStyle = TextStyle(
        fontSize: DesktopLayout.enabled ? 15 : 16, color: cs.onSurface);

    return Form(
      key: _formKey,
      child: SettingsPage(
        title: '创建群组',
        children: [
          // 群组头像
          Center(
            child: Semantics(
              button: true,
              label: '群组头像',
              child: GestureDetector(
                onTap: _pickGroupAvatar,
                child: Stack(
                  children: [
                    CircleAvatar(
                      radius: 48,
                      backgroundColor: cs.primary.withValues(alpha: 0.12),
                      backgroundImage: avatar != null
                          ? FileImage(File(avatar.path))
                          : null,
                      child: avatar == null
                          ? Icon(Icons.group_rounded,
                              size: 46, color: cs.primary)
                          : null,
                    ),
                    Positioned(
                      bottom: 0,
                      right: 0,
                      child: Container(
                        width: 32,
                        height: 32,
                        decoration: BoxDecoration(
                          color: cs.primary,
                          shape: BoxShape.circle,
                          border: Border.all(
                              color: SettingsColors.background(context),
                              width: 2.5),
                        ),
                        child: Icon(Icons.camera_alt_rounded,
                            size: 15, color: cs.onPrimary),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 24),
          SettingsGroup(children: [
            TextFormField(
              controller: _groupNameController,
              style: fieldStyle,
              decoration: _decoration('群组名称'),
              maxLength: 100,
              validator: (value) {
                if (value == null || value.trim().isEmpty) {
                  return '请输入群组名称';
                }
                return null;
              },
            ),
            TextFormField(
              controller: _descriptionController,
              style: fieldStyle,
              decoration: _decoration('群组描述（可选）'),
              minLines: 1,
              maxLines: 3,
              maxLength: 500,
            ),
          ]),
          SettingsPrimaryButton(label: '创建群组', onPressed: _createGroup),
        ],
      ),
    );
  }

  /// 创建群组
  Future<void> _createGroup() async {
    if (!_formKey.currentState!.validate()) {
      return;
    }

    final closeLoading = showLoadingDialog(context, message: '创建中...');
    try {
      // 先判断再建群：下面生成群密钥失败不会报错，会建出没有密钥的群
      SignalProtocolService().ensureIdentityWritable();
      final selfWrap =
          GroupKeySelfWrapService(groups: ref.read(groupServiceProvider));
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
      try {
        final crypto = SignalProtocolService();
        await selfWrap.markCreated(groupId);
        final groupKey = await crypto.generateGroupKey();
        const keyVersion = 1;
        await crypto.saveGroupKey(groupId, groupKey, keyVersion);
        // 不等结果：失败了启动和重连时会重试
        unawaited(selfWrap.uploadCreated(groupId));
      } catch (e) {
        debugPrint('群密钥生成失败（不影响群组创建）: $e');
      }

      closeLoading();
      if (mounted) {
        Navigator.pop(context);
        showSnackBar(
          context,
          avatarUploadFailed
              ? '群组已创建，头像上传失败可稍后在群设置中重试'
              : '群组创建成功',
        );
      }
    } catch (e) {
      closeLoading();
      if (mounted) {
        showErrorDialog(context, '创建失败', e.toString());
      }
    }
  }
}
