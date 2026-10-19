import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

/// 「删除对话」不勾选「为我和对方删除」时记下的水位线。
///
/// lastActiveAt 只精确到秒，所以额外记一份删除当时的未读数：
/// 同一秒到达的新消息靠未读数变化兜底，不会被永久藏掉。
@immutable
class HiddenMark {
  const HiddenMark(this.lastActiveAt, this.unreadCount);

  final int lastActiveAt;
  final int unreadCount;
}

/// 水位线的持久化入口。抽成接口是为了让测试注入内存实现——
/// widget 测试跑在假时钟里，等不了真实磁盘 IO。
abstract class HiddenConversationStore {
  Future<Map<int, HiddenMark>> load();
  Future<void> save(Map<int, HiddenMark> marks);
}

/// 生产实现：与置顶/归档同放在 `chat_local_state` box 里。
class HiveHiddenConversationStore implements HiddenConversationStore {
  static const String _boxName = 'chat_local_state';
  static const String _key = 'hidden_conversations';

  @override
  Future<Map<int, HiddenMark>> load() async {
    final parsed = <int, HiddenMark>{};
    try {
      final box = await Hive.openBox(_boxName);
      final raw = box.get(_key);
      if (raw is! Map) return parsed;
      raw.forEach((key, value) {
        final id = int.tryParse('$key');
        if (id == null) return;
        if (value is Map) {
          final at = _asInt(value['at']);
          if (at != null) {
            parsed[id] = HiddenMark(at, _asInt(value['unread']) ?? 0);
          }
        } else {
          final at = _asInt(value);
          if (at != null) parsed[id] = HiddenMark(at, 0);
        }
      });
    } catch (e) {
      // 读不到就当没有隐藏：宁可多显示，也不要把消息藏起来。
      debugPrint('读取本机已删除会话失败: $e');
    }
    return parsed;
  }

  @override
  Future<void> save(Map<int, HiddenMark> marks) async {
    final box = await Hive.openBox(_boxName);
    await box.put(_key, {
      for (final entry in marks.entries)
        '${entry.key}': {
          'at': entry.value.lastActiveAt,
          'unread': entry.value.unreadCount,
        },
    });
  }

  static int? _asInt(dynamic value) =>
      value is num ? value.toInt() : int.tryParse('$value');
}
