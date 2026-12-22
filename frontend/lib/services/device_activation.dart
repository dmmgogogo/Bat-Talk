/// 待授权设备转正的结果。
enum DeviceActivationResult {
  /// 已换成正式 token。
  activated,

  /// 服务器返回 ACTIVATE_FAILED（2205）：本机的钥不是账号当前的钥，按 identityMismatch 处理。
  rejected,

  /// 网络失败，可以重试。
  unavailable,
}

/// 用本机身份私钥回答服务器的挑战，把待授权 token 换成正式的（规格 1.5、6.7）。
///
/// 空实现，由 F2 完成，目前没有调用方。新 token 用 AuthService.replaceSession 保存，
/// 它会顺带作废待授权的那一对。
class DeviceActivation {
  Future<DeviceActivationResult> activate() async =>
      DeviceActivationResult.unavailable;
}
