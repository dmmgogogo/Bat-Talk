// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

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
  const ChatServicePill(this.text, {super.key})
      : small = false,
        warning = false;

  /// 气泡下面的小字标注，[warning] 是红底。
  const ChatServicePill.note(this.text, {super.key, this.warning = false})
      : small = true;

  final String text;
  final bool small;
  final bool warning;

  @override
  Widget build(BuildContext context) => Container(
        constraints:
            BoxConstraints(minHeight: small ? 0 : TgChat.dateHeight),
        padding: EdgeInsets.symmetric(
            horizontal: TgChat.datePadding, vertical: small ? 2 : 3),
        decoration: BoxDecoration(
          color: warning
              ? TgChatColors.of(context).warningPill
              : TgChatColors.of(context).datePill,
          borderRadius: BorderRadius.circular(TgChat.dateHeight / 2),
        ),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: small ? TgChat.timeSize : TgChat.dateTextSize,
            height: 16 / TgChat.dateTextSize,
            fontWeight: FontWeight.w500,
            color: Colors.white,
          ),
        ),
      );
}
