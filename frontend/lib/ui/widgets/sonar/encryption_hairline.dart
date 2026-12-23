import 'package:flutter/material.dart';
import 'safety_waveform.dart';

/// 加密状态常驻行：绿点（出现时呼吸一次）+ 小字提示，永远在、永远不打扰。
/// 文案是「说人话」的加密说明（比例字，非机器信息故不用 mono）。
/// 用于消息列表、会话页、群组列表顶部。可选右侧身份波形。
class EncryptionHairline extends StatelessWidget {
  final String text;
  final bool showWaveform;
  final String waveformSeed;

  /// 底部 1px 实色分隔线（列表/会话顶部用）。
  final bool divider;
  final EdgeInsetsGeometry padding;

  /// 行尾的附加内容（会话页放验证状态）。
  final Widget? trailing;

  /// 文字颜色，默认主色。
  final Color? color;

  const EncryptionHairline({
    super.key,
    required this.text,
    this.showWaveform = false,
    this.waveformSeed = '',
    this.divider = true,
    this.padding = const EdgeInsets.only(bottom: 11),
    this.trailing,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: padding,
      decoration: divider
          ? BoxDecoration(
              border: Border(bottom: BorderSide(color: Theme.of(context).dividerColor)),
            )
          : null,
      child: Row(
        children: [
          const _BreathingDot(),
          const SizedBox(width: 9),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: color ?? cs.primary),
            ),
          ),
          if (showWaveform) ...[
            const SizedBox(width: 12),
            SizedBox(
              width: 44,
              child: SafetyWaveform(
                seed: waveformSeed,
                color: cs.primary.withValues(alpha: 0.7),
                height: 11,
                strokeWidth: 1.2,
                samples: 22,
              ),
            ),
          ],
          if (trailing != null) ...[const SizedBox(width: 10), trailing!],
        ],
      ),
    );
  }
}

/// 加密绿点：出现时透明度和缩放呼吸一次，之后静止。
/// 不能循环：聊天页里它画在玻璃底（背景模糊）上，每一帧都要重做整块模糊。
class _BreathingDot extends StatefulWidget {
  const _BreathingDot();

  @override
  State<_BreathingDot> createState() => _BreathingDotState();
}

class _BreathingDotState extends State<_BreathingDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2600),
  )..forward();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        // 从最亮暗下去再亮回来，停在最亮
        final t = (2 * Curves.easeInOut.transform(_c.value) - 1).abs();
        return Opacity(
          opacity: 0.35 + 0.65 * t,
          child: Transform.scale(
            scale: 1 + 0.35 * t,
            child: Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(5),
              ),
            ),
          ),
        );
      },
    );
  }
}
