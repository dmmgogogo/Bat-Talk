import '../ui/i18n/app_text.dart';

/// 2 分钟内有活动视为在线（好友列表与会话顶栏共用同一口径）。
bool isOnlineNow(DateTime? lastSeenAt) =>
    lastSeenAt != null && DateTime.now().difference(lastSeenAt).inMinutes < 2;

/// 「在线 / x 分钟前在线 / …」文案，好友列表与会话顶栏共用。
String formatLastSeen(DateTime? lastSeenAt, AppText text) {
  if (lastSeenAt == null) return text.t('last_seen_recently');
  final diff = DateTime.now().difference(lastSeenAt);

  if (diff.inMinutes < 2) return text.t('online');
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
