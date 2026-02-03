import 'package:flutter/material.dart';
import 'package:hive/hive.dart';
import '../../../config/app_config.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _currentIndex = 0;

  final List<Widget> _pages = [
    const ChatListPage(),
    const ContactsPage(),
    const ProfilePage(),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Secure Chat'),
        actions: [
          IconButton(
            icon: const Icon(Icons.search),
            onPressed: () {
              // TODO: 实现搜索功能
            },
          ),
          IconButton(
            icon: const Icon(Icons.more_vert),
            onPressed: () {
              // TODO: 显示更多选项
            },
          ),
        ],
      ),
      body: _pages[_currentIndex],
      bottomNavigationBar: NavigationBar(
        selectedIndex: _currentIndex,
        onDestinationSelected: (index) {
          setState(() => _currentIndex = index);
        },
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.chat_bubble_outline),
            selectedIcon: Icon(Icons.chat_bubble),
            label: '消息',
          ),
          NavigationDestination(
            icon: Icon(Icons.people_outline),
            selectedIcon: Icon(Icons.people),
            label: '通讯录',
          ),
          NavigationDestination(
            icon: Icon(Icons.person_outline),
            selectedIcon: Icon(Icons.person),
            label: '我的',
          ),
        ],
      ),
    );
  }
}

// 聊天列表页
class ChatListPage extends StatelessWidget {
  const ChatListPage({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView.builder(
      itemCount: 5, // 示例数据
      itemBuilder: (context, index) {
        return ListTile(
          leading: CircleAvatar(
            child: Text('U$index'),
          ),
          title: Text('用户 $index'),
          subtitle: const Text('这是一条加密消息...'),
          trailing: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                '12:30',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (index < 2)
                Container(
                  margin: const EdgeInsets.only(top: 4),
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primary,
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    '${index + 1}',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onPrimary,
                      fontSize: 10,
                    ),
                  ),
                ),
            ],
          ),
          onTap: () {
            // TODO: 进入聊天详情页
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('点击了用户 $index')),
            );
          },
        );
      },
    );
  }
}

// 通讯录页
class ContactsPage extends StatelessWidget {
  const ContactsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView(
      children: [
        // 功能入口
        ListTile(
          leading: const Icon(Icons.person_add),
          title: const Text('添加好友'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () {
            // TODO: 添加好友
          },
        ),
        ListTile(
          leading: const Icon(Icons.group_add),
          title: const Text('创建群组'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () {
            // TODO: 创建群组
          },
        ),
        const Divider(),

        // 好友列表
        ...List.generate(
          10,
          (index) => ListTile(
            leading: CircleAvatar(
              child: Text('C$index'),
            ),
            title: Text('联系人 $index'),
            subtitle: const Text('在线'),
            onTap: () {
              // TODO: 查看联系人详情或开始聊天
            },
          ),
        ),
      ],
    );
  }
}

// 个人资料页
class ProfilePage extends StatelessWidget {
  const ProfilePage({super.key});

  @override
  Widget build(BuildContext context) {
    final box = Hive.box(AppConfig.userBox);
    final userId = box.get('user_id', defaultValue: 0);

    return ListView(
      children: [
        // 个人信息卡片
        Card(
          margin: const EdgeInsets.all(16),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                const CircleAvatar(
                  radius: 40,
                  child: Icon(Icons.person, size: 40),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '用户 $userId',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'ID: $userId',
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.qr_code),
                  onPressed: () {
                    // TODO: 显示二维码
                  },
                ),
              ],
            ),
          ),
        ),

        // 设置选项
        ListTile(
          leading: const Icon(Icons.security),
          title: const Text('隐私与安全'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () {},
        ),
        ListTile(
          leading: const Icon(Icons.vpn_key),
          title: const Text('密钥管理'),
          subtitle: const Text('Signal Protocol 密钥'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () {},
        ),
        ListTile(
          leading: const Icon(Icons.notifications),
          title: const Text('通知设置'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () {},
        ),
        ListTile(
          leading: const Icon(Icons.palette),
          title: const Text('外观设置'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () {},
        ),
        const Divider(),
        ListTile(
          leading: const Icon(Icons.info_outline),
          title: const Text('关于'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () {
            showAboutDialog(
              context: context,
              applicationName: 'Secure Chat',
              applicationVersion: '1.0.0',
              applicationIcon: const Icon(Icons.lock),
              children: [
                const Text('基于 Signal Protocol 的端到端加密聊天应用'),
                const SizedBox(height: 8),
                const Text('您的隐私完全受保护'),
              ],
            );
          },
        ),
        const SizedBox(height: 24),

        // 退出登录按钮
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: OutlinedButton(
            onPressed: () async {
              // 清除本地数据
              await Hive.box(AppConfig.userBox).clear();

              // 返回登录页
              if (context.mounted) {
                Navigator.of(context).pushReplacementNamed('/login');
              }
            },
            style: OutlinedButton.styleFrom(
              foregroundColor: Colors.red,
              side: const BorderSide(color: Colors.red),
            ),
            child: const Text('退出登录'),
          ),
        ),
      ],
    );
  }
}
