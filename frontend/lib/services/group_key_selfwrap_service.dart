/// 群主给自己包一份群密钥，供自己的其他设备取用（规格 4.2、4.3）。
///
/// 空实现，由 F4 完成。
class GroupKeySelfWrapService {
  /// 补传本机有密钥、自己是群主的群的自包，已传过的跳过。
  /// F3 在闸门放行后的启动和 WebSocket 重连时调用，可以重复调用，失败不抛异常。
  Future<void> run() async {}
}
