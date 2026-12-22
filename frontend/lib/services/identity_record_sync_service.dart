/// 联系人公钥记录和验证状态的跨设备同步（规格第 5 节）。
///
/// 空实现，由 F4 完成。
class IdentityRecordSyncService {
  /// 拉取、合并，与远端不同时再上传。
  /// F3 在启动、WebSocket 重连、收到 `self_sync`（kind=identity_record）时调用，
  /// 可以重复调用，失败不抛异常。
  Future<void> sync() async {}
}
