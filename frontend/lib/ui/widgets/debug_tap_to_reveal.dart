import 'dart:async';
import 'package:flutter/material.dart';

/// 隐藏式调试入口组件（独立可复用）
///
/// 包裹任意 Widget（如版本号文本），用户连续点击 [requiredTaps] 次后
/// 触发 [onUnlocked] 回调。类似 Android "关于手机 → 点击版本号 7 次开启开发者选项"。
///
/// 使用方式：
/// ```dart
/// DebugTapToReveal(
///   requiredTaps: 10,
///   onUnlocked: () => Navigator.push(context,
///     MaterialPageRoute(builder: (_) => const DebugLogScreen())),
///   child: Text('Version 1.0.0', style: TextStyle(color: Colors.grey)),
/// )
/// ```
///
/// 特性：
/// - 纯 StatefulWidget，不依赖任何状态管理库
/// - 点击间隔超过 [timeout] 自动重置计数
/// - 解锁前最后 3 次点击有微弱的触觉/视觉反馈（可选）
/// - 解锁后可通过 [cooldown] 防止重复触发
class DebugTapToReveal extends StatefulWidget {
  /// 需要连续点击的次数
  final int requiredTaps;

  /// 两次点击之间的最大间隔，超过则重置
  final Duration timeout;

  /// 解锁后的冷却时间，防止重复打开
  final Duration cooldown;

  /// 达到次数后的回调
  final VoidCallback onUnlocked;

  /// 接近解锁时是否显示倒计时提示（剩余 3 次开始），默认关闭更隐蔽
  final bool showCountdownHint;

  /// 被包裹的子 Widget
  final Widget child;

  const DebugTapToReveal({
    super.key,
    this.requiredTaps = 10,
    this.timeout = const Duration(seconds: 2),
    this.cooldown = const Duration(seconds: 3),
    this.showCountdownHint = false,
    required this.onUnlocked,
    required this.child,
  });

  @override
  State<DebugTapToReveal> createState() => _DebugTapToRevealState();
}

class _DebugTapToRevealState extends State<DebugTapToReveal> {
  int _tapCount = 0;
  Timer? _resetTimer;
  bool _coolingDown = false;

  @override
  void dispose() {
    _resetTimer?.cancel();
    super.dispose();
  }

  void _handleTap() {
    if (_coolingDown) return;

    // 重置超时计时器
    _resetTimer?.cancel();
    _resetTimer = Timer(widget.timeout, () {
      _tapCount = 0;
    });

    _tapCount++;

    // 快到了，给个提示
    if (widget.showCountdownHint) {
      final remaining = widget.requiredTaps - _tapCount;
      if (remaining > 0 && remaining <= 3) {
        _showHint(remaining);
      }
    }

    // 达到次数，解锁！
    if (_tapCount >= widget.requiredTaps) {
      _tapCount = 0;
      _resetTimer?.cancel();

      // 进入冷却
      _coolingDown = true;
      Future.delayed(widget.cooldown, () {
        if (mounted) _coolingDown = false;
      });

      widget.onUnlocked();
    }
  }

  void _showHint(int remaining) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          remaining == 1
              ? '🔓 One more tap...'
              : '🔒 $remaining taps to unlock debug',
          style: const TextStyle(fontSize: 12),
        ),
        duration: const Duration(milliseconds: 800),
        behavior: SnackBarBehavior.floating,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        margin: const EdgeInsets.only(bottom: 20, left: 60, right: 60),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _handleTap,
      child: widget.child,
    );
  }
}
