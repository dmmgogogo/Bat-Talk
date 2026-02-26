import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import '../../../providers/group_provider.dart';
import '../../../services/group_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../../theme/app_skin.dart';

class CreateGroupScreen extends ConsumerStatefulWidget {
  const CreateGroupScreen({super.key});

  @override
  ConsumerState<CreateGroupScreen> createState() => _CreateGroupScreenState();
}

class _CreateGroupScreenState extends ConsumerState<CreateGroupScreen> {
  final _formKey = GlobalKey<FormState>();
  final _groupNameController = TextEditingController();
  final _descriptionController = TextEditingController();
  int _maxMembers = 500;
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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('创建群组'),
      ),
      body: AppSkin.background(
        child: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: AppSkin.panelDecoration(context),
                child: Column(
                  children: [
                    // 群组头像
                    Center(
                      child: Stack(
                        children: [
                          CircleAvatar(
                            radius: 50,
                            backgroundColor: theme.colorScheme.primaryContainer,
                            backgroundImage: _selectedAvatar != null
                                ? FileImage(File(_selectedAvatar!.path))
                                : null,
                            child: _selectedAvatar == null
                                ? Icon(
                                    Icons.group,
                                    size: 50,
                                    color: theme.colorScheme.onPrimaryContainer,
                                  )
                                : null,
                          ),
                          Positioned(
                            bottom: 0,
                            right: 0,
                            child: CircleAvatar(
                              radius: 18,
                              backgroundColor: theme.colorScheme.primary,
                              child: IconButton(
                                icon: Icon(
                                  Icons.camera_alt,
                                  size: 18,
                                  color: theme.colorScheme.onPrimary,
                                ),
                                onPressed: _pickGroupAvatar,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 32),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // 群组名称
              TextFormField(
                controller: _groupNameController,
                decoration: const InputDecoration(
                  labelText: '群组名称',
                  hintText: '请输入群组名称',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.group),
                ),
                maxLength: 100,
                validator: (value) {
                  if (value == null || value.trim().isEmpty) {
                    return '请输入群组名称';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 16),

              // 群组描述
              TextFormField(
                controller: _descriptionController,
                decoration: const InputDecoration(
                  labelText: '群组描述（可选）',
                  hintText: '请输入群组描述',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.description),
                ),
                maxLines: 3,
                maxLength: 500,
              ),
              const SizedBox(height: 16),

              // 最大成员数
              Container(
                decoration: AppSkin.panelDecoration(context),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            '最大成员数',
                            style: theme.textTheme.titleMedium,
                          ),
                          Text(
                            '$_maxMembers 人',
                            style: theme.textTheme.titleMedium?.copyWith(
                              color: theme.colorScheme.primary,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Slider(
                        value: _maxMembers.toDouble(),
                        min: 10,
                        max: 5000,
                        divisions: 50,
                        label: '$_maxMembers',
                        onChanged: (value) {
                          setState(() {
                            _maxMembers = value.round();
                          });
                        },
                      ),
                      Text(
                        '建议：小型群组 10-100 人，大型群组 500-5000 人',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 32),

              // 创建按钮
              FilledButton.icon(
                onPressed: _createGroup,
                icon: const Icon(Icons.check),
                label: const Text('创建群组'),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 创建群组
  Future<void> _createGroup() async {
    if (!_formKey.currentState!.validate()) {
      return;
    }

    try {
      showLoadingDialog(context, message: '创建中...');

      final groupId = await ref.read(groupListProvider.notifier).createGroup(
            groupName: _groupNameController.text.trim(),
            description: _descriptionController.text.trim().isNotEmpty
                ? _descriptionController.text.trim()
                : null,
            maxMembers: _maxMembers,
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
        final groupKey = await crypto.generateGroupKey();
        const keyVersion = 1;
        await crypto.saveGroupKey(groupId, groupKey, keyVersion);
      } catch (e) {
        debugPrint('群密钥生成失败（不影响群组创建）: $e');
      }

      if (mounted) {
        Navigator.pop(context);
        Navigator.pop(context);
        showSnackBar(
          context,
          avatarUploadFailed
              ? '群组已创建，头像上传失败可稍后在群设置中重试'
              : '群组创建成功！群组 ID: $groupId',
        );
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        showErrorDialog(context, '创建失败', e.toString());
      }
    }
  }
}
