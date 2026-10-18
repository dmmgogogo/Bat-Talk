import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../i18n/app_language_provider.dart';
import '../../../i18n/app_text.dart';

/// 消息跨天时插在中间的日期小胶囊（今天 / 昨天 / 10月12日），单聊群聊共用。
class ChatDateSeparator extends StatelessWidget {
  final DateTime date;
  final AppLanguage language;
  final AppText text;

  const ChatDateSeparator({
    super.key,
    required this.date,
    required this.language,
    required this.text,
  });

  static String label(DateTime date, AppLanguage language, AppText text) {
    final now = DateTime.now();
    if (DateUtils.isSameDay(date, now)) return text.t('today');
    if (DateUtils.isSameDay(date, now.subtract(const Duration(days: 1)))) {
      return text.t('yesterday');
    }
    final sameYear = date.year == now.year;
    if (language == AppLanguage.en) {
      return DateFormat(sameYear ? 'MMM d' : 'MMM d, y', 'en_US').format(date);
    }
    // 中文、日文都用「月日」写法
    return sameYear
        ? '${date.month}月${date.day}日'
        : '${date.year}年${date.month}月${date.day}日';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
            color: cs.surface.withValues(alpha: 0.85),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            label(date, language, text),
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}
