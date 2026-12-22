import 'package:hive/hive.dart';

/// 服务端消息 ID；本机临时 ID（毫秒时间戳）、占位通知（负数）和 0 都返回 null。
int? serverMessageId(int id) => id > 0 && id < 1000000000000 ? id : null;

/// v3 消息的 `mid → 最小服务端 ID`，用来识别服务器重放的消息
/// （docs/e2ee-hardening-implementation.md 1.4「去重」）。
///
/// 每个账号的每个会话一个 Hive box，一条记录几十字节，用到时才打开。
/// 值是服务端 ID；还没有 ID 时是 message_key（WebSocket 推送）或空串（本机刚加密）。
///
/// 永久保存：清空聊天、删除会话、退出登录都不能清，否则服务器可以把旧消息换个 ID
/// 重新发一遍。只能登记解密成功后返回的 mid。
class MessageIdLedger {
  const MessageIdLedger();

  static String boxName(String accountPrefix, String conversation) =>
      'mids_$accountPrefix$conversation';

  /// 本机发送前登记。
  Future<void> registerSent(String boxName, String mid) async {
    final box = await Hive.openBox(boxName);
    await box.put(mid, '');
  }

  /// 登记收到的消息，返回它能不能显示。同一个 mid 只认 ID 最小的那条。
  ///
  /// [id] 是服务端 ID；没有时（WebSocket 推送）靠 [messageKey] 认出同一条。
  Future<bool> claim(String boxName, String mid,
      {required int? id, required String messageKey}) async {
    final box = await Hive.openBox(boxName);
    final known = box.get(mid);
    if (known is int) {
      if (id == null || id > known) return false;
      if (id == known) return true;
    } else if (known != null && id == null) {
      return known == messageKey;
    }
    await box.put(mid, id ?? messageKey);
    return true;
  }
}

/// 列表里同一个 mid 只留服务端 ID 最小的一条；没有服务端 ID 的排在最后。
List<T> keepSmallestId<T>(List<T> messages,
    {required String? Function(T) midOf, required int Function(T) idOf}) {
  const noId = 1 << 52;
  int rank(T m) => serverMessageId(idOf(m)) ?? noId;
  final smallest = <String, int>{};
  for (final m in messages) {
    final mid = midOf(m);
    if (mid == null) continue;
    final id = rank(m);
    if (id < (smallest[mid] ?? noId + 1)) smallest[mid] = id;
  }
  if (smallest.isEmpty) return messages;
  final kept = <String>{};
  return [
    for (final m in messages)
      if (midOf(m) case final mid?)
        if (rank(m) == smallest[mid] && kept.add(mid)) m else ...[]
      else
        m,
  ];
}
