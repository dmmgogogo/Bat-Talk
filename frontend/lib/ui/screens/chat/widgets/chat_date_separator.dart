import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../i18n/app_language_provider.dart';
import '../../../i18n/app_text.dart';
import '../../../theme/tg_chat_metrics.dart';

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
    // 上面那条气泡已经带了间距
    return Padding(
      padding: const EdgeInsets.only(
          top: TgChat.dateGap - TgChat.bubbleGap, bottom: TgChat.dateGap),
      child: Center(child: ChatServicePill(label(date, language, text))),
    );
  }
}

/// 日期、系统提示共用的深色半透明胶囊，白字。长的提示会换行。
class ChatServicePill extends StatelessWidget {
  const ChatServicePill(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Container(
        constraints: const BoxConstraints(minHeight: TgChat.dateHeight),
        padding: const EdgeInsets.symmetric(
            horizontal: TgChat.datePadding, vertical: 3),
        decoration: BoxDecoration(
          color: TgChatColors.of(context).datePill,
          borderRadius: BorderRadius.circular(TgChat.dateHeight / 2),
        ),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: TgChat.dateTextSize,
            height: 16 / TgChat.dateTextSize,
            fontWeight: FontWeight.w500,
            color: Colors.white,
          ),
        ),
      );
}
