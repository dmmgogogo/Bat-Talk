import '../websocket_service.dart';

/// 消息和同步事件的增量拉取（规格 3.4 到 3.6）。
///
/// 空实现，由 F3 完成。
class SyncCoordinator {
  /// WebSocket 每次连上后调用：依次拉同步事件、会话和群列表、各会话增量。
  Future<void> syncAll() async {}

  /// 收到 [WsMessageType.selfSync] 时调用，按 `metadata.kind` 拉对应的数据，
  /// 同一目标 300 毫秒内的多次触发合并成一次。
  void handleSelfSync(WsMessage message) {}
}
