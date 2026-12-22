import 'package:flutter/widgets.dart';

/// 「我的」页里的「检查更新」行（方案 4.6）：有新版时带红点，点击调
/// UpdateCoordinator.instance.checkManually。不需要参数，放进列表即可。
///
/// 现在不占位置，U2 填写。
class UpdateTile extends StatelessWidget {
  const UpdateTile({super.key});

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
