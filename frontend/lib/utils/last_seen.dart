// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import '../ui/i18n/app_text.dart';

/// 是否在线（好友列表与会话顶栏共用同一口径）。
/// [online] 是服务端快照 / WS 上下线事件给出的确定值，有就用它；
/// 为 null 时（老后端不返回 is_online 等）退回「2 分钟内有活动视为在线」的推算。
bool isOnlineNow(DateTime? lastSeenAt, {bool? online}) =>
    online ??
    (lastSeenAt != null && DateTime.now().difference(lastSeenAt).inMinutes < 2);

/// 「在线 / 刚刚在线 / x 分钟前在线 / …」文案，好友列表与会话顶栏共用。[online] 同上。
String formatLastSeen(DateTime? lastSeenAt, AppText text, {bool? online}) {
  if (online == true) return text.t('online');
  if (lastSeenAt == null) return text.t('last_seen_recently');
  final diff = DateTime.now().difference(lastSeenAt);

  if (diff.inMinutes < 2) {
    // 已确定离线时不能再按时间推算成「在线」：刚下线的人 last_seen_at 正好是最新的
    return text.t(online == false ? 'last_seen_just_now' : 'online');
  }
  if (diff.inMinutes < 60) {
    return text
        .t('last_seen_minutes_ago')
        .replaceAll('{count}', '${diff.inMinutes}');
  }
  if (diff.inHours < 24) {
    return text
        .t('last_seen_hours_ago')
        .replaceAll('{count}', '${diff.inHours}');
  }
  if (diff.inDays == 1) return text.t('last_seen_yesterday');
  if (diff.inDays < 30) {
    return text
        .t('last_seen_days_ago')
        .replaceAll('{count}', '${diff.inDays}');
  }
  return text.t('last_seen_long_ago');
}
