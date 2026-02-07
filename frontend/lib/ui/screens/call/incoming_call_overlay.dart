import 'dart:async';
import 'package:flutter/material.dart';
import '../../../services/call_service.dart';
import 'call_screen.dart';

/// 来电弹窗管理器
///
/// 在 App 全局监听 CallService 来电事件，弹出来电通知。
/// 通常在 HomeScreen 初始化时调用 [IncomingCallManager.initialize]。
class IncomingCallManager {
  static final IncomingCallManager _instance = IncomingCallManager._internal();
  factory IncomingCallManager() => _instance;
  IncomingCallManager._internal();

  final CallService _callService = CallService();
  StreamSubscription<CallStateEvent>? _sub;
  bool _isShowing = false;

  /// 全局导航 Key
  static GlobalKey<NavigatorState>? navigatorKey;

  /// 初始化来电监听
  void initialize(GlobalKey<NavigatorState> navKey) {
    navigatorKey = navKey;
    _sub?.cancel();
    _sub = _callService.stateStream.listen(_onCallState);
  }

  void _onCallState(CallStateEvent event) {
    if (event.state == CallState.incoming && !_isShowing) {
      _showIncomingCallDialog(event.remoteUserId ?? 0);
    }
  }

  void _showIncomingCallDialog(int callerUserId) {
    final context = navigatorKey?.currentContext;
    if (context == null) return;

    _isShowing = true;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _IncomingCallDialog(
        callerUserId: callerUserId,
        onAccept: () {
          Navigator.of(ctx).pop();
          _isShowing = false;
          // 跳转到通话页面
          navigatorKey?.currentState?.push(
            MaterialPageRoute(
              builder: (_) => CallScreen(
                contactId: callerUserId,
                contactName: '用户 $callerUserId',
                isOutgoing: false,
              ),
            ),
          );
          _callService.answerCall();
        },
        onReject: () {
          Navigator.of(ctx).pop();
          _isShowing = false;
          _callService.rejectCall();
        },
      ),
    ).then((_) => _isShowing = false);
  }

  void dispose() {
    _sub?.cancel();
  }
}

/// 来电弹窗
class _IncomingCallDialog extends StatefulWidget {
  final int callerUserId;
  final VoidCallback onAccept;
  final VoidCallback onReject;

  const _IncomingCallDialog({
    required this.callerUserId,
    required this.onAccept,
    required this.onReject,
  });

  @override
  State<_IncomingCallDialog> createState() => _IncomingCallDialogState();
}

class _IncomingCallDialogState extends State<_IncomingCallDialog>
    with SingleTickerProviderStateMixin {
  late AnimationController _anim;
  StreamSubscription<CallStateEvent>? _stateSub;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat(reverse: true);

    // 如果通话状态变了（比如对方挂断），自动关闭弹窗
    _stateSub = CallService().stateStream.listen((event) {
      if (event.state != CallState.incoming && mounted) {
        Navigator.of(context).pop();
      }
    });
  }

  @override
  void dispose() {
    _anim.dispose();
    _stateSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Center(
      child: Container(
        width: 300,
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: const Color(0xFF101D36),
          borderRadius: BorderRadius.circular(24),
          border: Border.all(
            color: Colors.greenAccent.withOpacity(0.2),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.5),
              blurRadius: 30,
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 加密标识
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.lock_outline,
                  size: 12,
                  color: Colors.greenAccent.withOpacity(0.7),
                ),
                const SizedBox(width: 4),
                Text(
                  '加密语音通话',
                  style: TextStyle(
                    color: Colors.greenAccent.withOpacity(0.7),
                    fontSize: 11,
                  ),
                ),
              ],
            ),

            const SizedBox(height: 20),

            // 头像
            AnimatedBuilder(
              animation: _anim,
              builder: (_, __) {
                return Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: LinearGradient(
                      colors: [
                        theme.colorScheme.primary.withOpacity(0.3),
                        theme.colorScheme.secondary.withOpacity(0.3),
                      ],
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.greenAccent.withOpacity(
                          0.1 + _anim.value * 0.15,
                        ),
                        blurRadius: 20 + _anim.value * 10,
                      ),
                    ],
                  ),
                  child: const Icon(
                    Icons.call,
                    color: Colors.greenAccent,
                    size: 32,
                  ),
                );
              },
            ),

            const SizedBox(height: 16),

            Text(
              '用户 ${widget.callerUserId}',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontWeight: FontWeight.w600,
              ),
            ),

            const SizedBox(height: 4),

            const Text(
              '语音通话',
              style: TextStyle(color: Colors.white60, fontSize: 14),
            ),

            const SizedBox(height: 24),

            // 接听 / 拒绝按钮
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                // 拒绝
                GestureDetector(
                  onTap: widget.onReject,
                  child: Container(
                    width: 56,
                    height: 56,
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: Colors.red,
                    ),
                    child: const Icon(
                      Icons.call_end,
                      color: Colors.white,
                      size: 26,
                    ),
                  ),
                ),
                // 接听
                GestureDetector(
                  onTap: widget.onAccept,
                  child: Container(
                    width: 56,
                    height: 56,
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: Colors.green,
                    ),
                    child: const Icon(
                      Icons.call,
                      color: Colors.white,
                      size: 26,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
