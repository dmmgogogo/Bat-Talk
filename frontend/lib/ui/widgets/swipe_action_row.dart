import 'package:flutter/material.dart';

/// 左滑露出的单个操作按钮描述。
class SwipeAction {
  const SwipeAction({
    required this.icon,
    required this.label,
    required this.background,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color background;
  final VoidCallback onTap;
}

/// 左滑操作条（自绘，不额外引第三方依赖）。
/// 按钮随手势从右侧滑入，同一时刻只允许一行展开，由 [openRowId] 协调。
class SwipeActionRow extends StatefulWidget {
  const SwipeActionRow({
    super.key,
    required this.rowId,
    required this.openRowId,
    required this.actions,
    required this.child,
  });

  /// 按值比较，例如 DetailTarget。
  final Object rowId;
  final ValueNotifier<Object?> openRowId;
  final List<SwipeAction> actions;
  final Widget child;

  @override
  State<SwipeActionRow> createState() => _SwipeActionRowState();
}

class _SwipeActionRowState extends State<SwipeActionRow>
    with SingleTickerProviderStateMixin {
  static const double _actionWidth = 78;

  late final AnimationController _controller;

  double get _maxExtent => _actionWidth * widget.actions.length;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
    );
    widget.openRowId.addListener(_handleOpenRowChanged);
  }

  @override
  void dispose() {
    widget.openRowId.removeListener(_handleOpenRowChanged);
    _controller.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant SwipeActionRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 兜底：万一这一行被复用给了别的会话，立刻收起，不让展开的按钮换目标。
    if (oldWidget.rowId != widget.rowId && _controller.value > 0) {
      _controller.value = 0;
    }
  }

  void _handleOpenRowChanged() {
    if (widget.openRowId.value != widget.rowId && _controller.value > 0) {
      _controller.reverse();
    }
  }

  void _open() {
    _controller.forward();
    widget.openRowId.value = widget.rowId;
  }

  void _close() {
    _controller.reverse();
    if (widget.openRowId.value == widget.rowId) {
      widget.openRowId.value = null;
    }
  }

  void _handleDragUpdate(DragUpdateDetails details) {
    final delta = details.primaryDelta ?? 0;
    _controller.value =
        (_controller.value - delta / _maxExtent).clamp(0.0, 1.0);
  }

  void _handleDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    if (velocity < -300) {
      _open();
    } else if (velocity > 300) {
      _close();
    } else if (_controller.value > 0.45) {
      _open();
    } else {
      _close();
    }
  }

  void _runAction(SwipeAction action) {
    _close();
    action.onTap();
  }

  Widget _buildAction(SwipeAction action, double progress) {
    return GestureDetector(
      onTap: () => _runAction(action),
      child: Container(
        width: _actionWidth * progress,
        color: action.background,
        // 按钮内容保持原始宽度并裁切，滑出时是「滑入」而不是被压扁。
        child: ClipRect(
          child: OverflowBox(
            minWidth: _actionWidth,
            maxWidth: _actionWidth,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(action.icon, size: 21, color: Colors.white),
                const SizedBox(height: 4),
                Text(
                  action.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 11),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onHorizontalDragUpdate: _handleDragUpdate,
      onHorizontalDragEnd: _handleDragEnd,
      child: AnimatedBuilder(
        animation: _controller,
        child: widget.child,
        builder: (context, child) {
          final progress = _controller.value;
          final offset = _maxExtent * progress;
          return Stack(
            children: [
              // 完全关闭时不建按钮，避免读屏软件念到看不见的操作。
              if (progress > 0)
                Positioned.fill(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      for (final action in widget.actions)
                        _buildAction(action, progress),
                    ],
                  ),
                ),
              Transform.translate(
                offset: Offset(-offset, 0),
                child: child,
              ),
              // 展开状态下先吃掉正文区域的点击，避免误进聊天页。
              if (offset > 0)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  right: offset,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _close,
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
