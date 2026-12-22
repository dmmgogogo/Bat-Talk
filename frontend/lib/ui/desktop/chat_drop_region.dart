import 'package:flutter/widgets.dart';

/// 聊天页的文件拖放区（方案 1.7），包在 _buildChatBody 外面。
///
/// 手机直接返回 [child]。桌面用 desktop_drop 的 DropTarget，拖入时盖一层提示，
/// 松开后弹确认框，确认的文件先复制到应用临时目录，再交给 [onFiles]。
/// 现在两边都直接返回 [child]，D6b 填写。
///
/// desktop_drop 用的是 0.8（0.9 要求更新的 Flutter）：回调是同步的 onDragDone。
class ChatDropRegion extends StatelessWidget {
  const ChatDropRegion({
    super.key,
    required this.child,
    required this.onFiles,
    this.enabled = true,
  });

  final Widget child;

  /// 用户确认要发送的文件，都是应用临时目录里的副本，不含超过
  /// AppConfig.maxFileSize 的。传页面的 sendLocalFiles。
  final Future<void> Function(List<String> paths) onFiles;

  /// 当前不能发消息（如已不在群里）时传 false，不接受拖放。
  final bool enabled;

  @override
  Widget build(BuildContext context) => child;
}
