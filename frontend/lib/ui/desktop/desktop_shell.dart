import 'package:flutter/widgets.dart';

import 'desktop_nav.dart';

/// 桌面的双栏外壳（方案 1.1、1.2、1.7）。HomeScreen 只在 DesktopLayout.enabled
/// 时用它包住现有的 Scaffold，手机的组件树里没有它。
///
/// 现在直接返回 [master]，D5a 填写分栏、快捷键，并订阅 DesktopBridge.menuCommands。
class DesktopShell extends StatelessWidget {
  const DesktopShell({
    super.key,
    required this.master,
    required this.currentTab,
    required this.onSelectTab,
  });

  /// 左栏内容：现有的首页（四个标签和底栏）。
  final Widget master;

  /// 当前标签，决定上一个 / 下一个会话取哪个列表的顺序。
  final DesktopTab currentTab;

  /// ⌘1 到 ⌘4、⌘F、⌘, 切换标签时调用。
  final ValueChanged<DesktopTab> onSelectTab;

  @override
  Widget build(BuildContext context) => master;
}
