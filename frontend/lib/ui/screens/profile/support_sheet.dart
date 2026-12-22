import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/user_profile.dart';
import '../../../services/support_service.dart';
import '../../../utils/debug_log_buffer.dart';
import '../../../utils/dialogs.dart';
import '../../../utils/exceptions.dart';
import '../../i18n/app_text.dart';
import '../../widgets/sonar/skin_avatar.dart';

/// 设置页的「支持一下」：选金额、付款。
mixin SupportSheet<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  static const List<double> _supportAmounts = [
    1,
    5,
    10,
    50,
    100,
    300,
    500,
    1000,
  ];

  final SupportService _supportService = SupportService();

  int resolveSupportLevel(UserProfile profile) {
    if (profile.supportLevel > 0) {
      return profile.supportLevel.clamp(1, 9);
    }
    return _resolveVipLevel(profile.supportTotalAmount);
  }

  String _supportLevelName(int level, AppText text) {
    return switch (level) {
      1 => text.t('support_level_1'),
      2 => text.t('support_level_2'),
      3 => text.t('support_level_3'),
      4 => text.t('support_level_4'),
      5 => text.t('support_level_5'),
      _ => 'VIP$level',
    };
  }

  Future<void> showSupportSheet(UserProfile profile, AppText text) async {
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    double amount = 1;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) {
          final amountIndex = _amountIndex(amount);
          final supportLevel = _resolveVipLevel(amount);
          final levelName = _supportLevelName(supportLevel, text);
          final levelText = text
              .t('support_level_label')
              .replaceAll('{level}', supportLevel.toString());
          final sliderT = _supportAmounts.length <= 1
              ? 0.0
              : (amountIndex / (_supportAmounts.length - 1))
                  .clamp(0.0, 1.0)
                  .toDouble();
          final sliderColor = Color.lerp(
            const Color(0xFF35A8FF),
            const Color(0xFF0D4FD8),
            sliderT,
          )!;
          final amountBadgeColor = Color.lerp(
            const Color(0xFF2A8DFF),
            const Color(0xFFFF3B30),
            sliderT,
          )!;
          final moodIcon = _supportMoodIcon(amount);
          final moodColor = _supportMoodColor(amount);

          return SafeArea(
            child: Container(
              margin: const EdgeInsets.all(12),
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surface,
                borderRadius: BorderRadius.circular(22),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          text.t('support_title'),
                          style: Theme.of(context)
                              .textTheme
                              .titleLarge
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      IconButton(
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                  Text(
                    text.t('support_subtitle'),
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: 14),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(16),
                      color: Theme.of(context)
                          .colorScheme
                          .primary
                          .withValues(alpha: 0.08),
                    ),
                    child: Row(
                      children: [
                        // 与资料页头像同一组件：相对路径要补成完整地址，裸 NetworkImage 加载不出来
                        SkinAvatar(
                          seed: profile.username,
                          label: profile.displayName.isNotEmpty
                              ? profile.displayName[0].toUpperCase()
                              : '?',
                          size: 44,
                          avatarUrl: profile.avatarUrl,
                          circle: true,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '@${profile.username}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 4),
                              Row(
                                children: [
                                  AnimatedContainer(
                                    duration: const Duration(milliseconds: 180),
                                    curve: Curves.easeOut,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: amountBadgeColor,
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Text(
                                      '\$${amount.toStringAsFixed(2)}',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      '$levelText · $levelName',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        AnimatedSwitcher(
                          duration: const Duration(milliseconds: 220),
                          transitionBuilder: (child, animation) {
                            return ScaleTransition(
                                scale: animation, child: child);
                          },
                          child: Icon(
                            moodIcon,
                            key: ValueKey<IconData>(moodIcon),
                            size: 21,
                            color: moodColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(text.t('support_drag_amount')),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: sliderColor,
                      inactiveTrackColor: sliderColor.withValues(alpha: 0.2),
                      thumbColor: sliderColor,
                      overlayColor: sliderColor.withValues(alpha: 0.2),
                      activeTickMarkColor: sliderColor,
                      inactiveTickMarkColor:
                          sliderColor.withValues(alpha: 0.35),
                    ),
                    child: Slider(
                      value: amountIndex.toDouble(),
                      min: 0,
                      max: (_supportAmounts.length - 1).toDouble(),
                      divisions: _supportAmounts.length - 1,
                      label: amount.toStringAsFixed(0),
                      onChanged: (value) {
                        final nextAmount = _supportAmounts[value.round()];
                        setSheetState(() => amount = nextAmount);
                      },
                    ),
                  ),
                  Text(
                    isIos
                        ? text.t('support_payment_ios')
                        : text.t('support_payment_android'),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: 14),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: sliderColor,
                        foregroundColor: Colors.white,
                      ),
                      onPressed: () => _onSupportPay(
                        amount,
                        isIos,
                        text,
                        sheetContext: context,
                      ),
                      child: Text(text.t('support_pay_now')),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _onSupportPay(
    double amount,
    bool isIos,
    AppText text, {
    required BuildContext sheetContext,
  }) async {
    void logStep(String message) {
      final line =
          '[IAP] ${DateTime.now().toIso8601String().substring(11, 19)} $message';
      DebugLogBuffer.instance.add(line);
    }

    if (!isIos) {
      Navigator.pop(sheetContext);
      showSnackBar(
        context,
        '${text.t('support_payment_pending')} (Stripe, \$${amount.toStringAsFixed(2)})',
      );
      return;
    }

    final closeLoading = showLoadingDialog(context,
        message: text.t('support_payment_processing'));
    try {
      await _supportService.purchaseIOSSupport(
        amount: amount,
        onDebugEvent: logStep,
      );
      if (mounted) {
        closeLoading();
      }
      if (sheetContext.mounted) {
        Navigator.pop(sheetContext); // support sheet
      }
      if (mounted) {
        showSnackBar(
          context,
          '${text.t('support_payment_success')} \$${amount.toStringAsFixed(2)}',
        );
      }
    } catch (e) {
      logStep('error=$e');
      if (mounted) {
        closeLoading();
        showSnackBar(
          context,
          '${text.t('support_payment_failed')}: ${errorText(e)}',
        );
      }
    }
  }

  double _nearestSupportAmount(double amount) {
    var nearest = _supportAmounts.first;
    var minDiff = (amount - nearest).abs();
    for (final candidate in _supportAmounts.skip(1)) {
      final diff = (amount - candidate).abs();
      if (diff < minDiff) {
        minDiff = diff;
        nearest = candidate;
      }
    }
    return nearest;
  }

  int _amountIndex(double amount) {
    for (var i = 0; i < _supportAmounts.length; i++) {
      if ((_supportAmounts[i] - amount).abs() < 0.001) {
        return i;
      }
    }
    return _supportAmounts.indexOf(_nearestSupportAmount(amount));
  }

  int _resolveVipLevel(double totalAmount) {
    if (totalAmount >= 1000) return 9;
    if (totalAmount >= 500) return 8;
    if (totalAmount >= 300) return 7;
    if (totalAmount >= 100) return 6;
    if (totalAmount >= 50) return 5;
    if (totalAmount >= 30) return 4;
    if (totalAmount >= 10) return 3;
    if (totalAmount >= 5) return 2;
    if (totalAmount >= 1) return 1;
    return 0;
  }

  IconData _supportMoodIcon(double amount) {
    if (amount < 5) return Icons.sentiment_satisfied_alt;
    if (amount < 10) return Icons.sentiment_very_satisfied;
    if (amount < 50) return Icons.emoji_emotions;
    if (amount < 100) return Icons.celebration_rounded;
    if (amount < 300) return Icons.local_fire_department_rounded;
    if (amount < 500) return Icons.whatshot;
    if (amount < 1000) return Icons.rocket_launch_rounded;
    return Icons.auto_awesome_rounded;
  }

  Color _supportMoodColor(double amount) {
    if (amount < 5) return const Color(0xFF6FE3FF);
    if (amount < 10) return const Color(0xFF55CBFF);
    if (amount < 50) return const Color(0xFF43B3FF);
    if (amount < 100) return const Color(0xFF3E8FFF);
    if (amount < 300) return const Color(0xFF8F7BFF);
    if (amount < 500) return const Color(0xFFFFA23F);
    if (amount < 1000) return const Color(0xFFFF7C61);
    return const Color(0xFFFF5C72);
  }
}

/// 支持过的人的等级徽章。
class SupportBadge extends StatefulWidget {
  final int level;

  const SupportBadge({
    super.key,
    required this.level,
  });

  @override
  State<SupportBadge> createState() => _SupportBadgeState();
}

class _SupportBadgeState extends State<SupportBadge>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _controller;
  bool _isInForeground = true;
  bool _isAnimating = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isInForeground = state == AppLifecycleState.resumed;
    _syncAnimation();
  }

  void _syncAnimation() {
    final shouldAnimate = _isInForeground && TickerMode.of(context);
    if (shouldAnimate == _isAnimating) return;
    _isAnimating = shouldAnimate;
    if (_isAnimating) {
      _controller.repeat(reverse: true);
    } else {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _syncAnimation();
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final scale = 0.96 + (_controller.value * 0.08);
        return Transform.scale(
          scale: scale,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              gradient: LinearGradient(
                colors: [
                  Color.lerp(
                    const Color(0xFF47D7FF),
                    const Color(0xFFFFD56A),
                    _controller.value,
                  )!,
                  Color.lerp(
                    const Color(0xFF7A7BFF),
                    const Color(0xFFFF6A8B),
                    _controller.value,
                  )!,
                ],
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.workspace_premium,
                  size: 14,
                  color: Colors.white,
                ),
                const SizedBox(width: 4),
                Text(
                  'Lv.${widget.level}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
