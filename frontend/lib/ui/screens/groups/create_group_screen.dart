import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../providers/group_provider.dart';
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
  bool _isPrivate = false;
  int _maxMembers = 500;

  @override
  void dispose() {
    _groupNameController.dispose();
    _descriptionController.dispose();
    super.dispose();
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
                            child: Icon(
                              Icons.group,
                              size: 50,
                              color: theme.colorScheme.onPrimaryContainer,
                            ),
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
                                onPressed: () {
                                  // TODO: 选择头像
                                  showSnackBar(context, '头像功能待实现');
                                },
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

              // 私密群组开关
              SwitchListTile(
                title: const Text('私密群组'),
                subtitle: const Text('私密群组需要邀请码才能加入'),
                value: _isPrivate,
                onChanged: (value) {
                  setState(() {
                    _isPrivate = value;
                  });
                },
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
            isPrivate: _isPrivate,
            maxMembers: _maxMembers,
          );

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
        showSnackBar(context, '群组创建成功！群组 ID: $groupId');
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        showErrorDialog(context, '创建失败', e.toString());
      }
    }
  }
}
