import 'package:flutter/material.dart';
import 'package:hive/hive.dart';
import '../../../config/app_config.dart';
import '../../theme/app_skin.dart';

class DebugTokenScreen extends StatelessWidget {
  const DebugTokenScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');
    final userId = box.get('user_id');
    final refreshToken = box.get('refresh_token');

    return Scaffold(
      appBar: AppBar(title: const Text('Token 调试')),
      body: AppSkin.background(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _buildSection(context, 'User ID', userId?.toString() ?? 'null'),
            _buildSection(context, 'Token', token?.toString() ?? 'null'),
            _buildSection(
              context,
              'Refresh Token',
              refreshToken?.toString() ?? 'null',
            ),
            const SizedBox(height: 20),
            ElevatedButton(
              onPressed: () {
                box.clear();
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('已清除所有数据')),
                );
              },
              child: const Text('清除所有数据'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSection(BuildContext context, String title, String value) {
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      decoration: AppSkin.panelDecoration(context),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            SelectableText(
              value,
              style: const TextStyle(
                fontSize: 12,
                fontFamily: 'monospace',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
