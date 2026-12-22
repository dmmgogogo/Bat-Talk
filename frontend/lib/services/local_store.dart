import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hive/hive.dart';

/// 取不到本地数据的主钥。[reason] 只进日志，不含密钥内容，不直接显示给用户。
class LocalStoreUnavailable implements Exception {
  const LocalStoreUnavailable(this.reason);

  final String reason;

  @override
  String toString() => 'LocalStoreUnavailable: $reason';
}

/// 打开 Hive box 的唯一入口（方案 3.1）。
///
/// 手机：不加密，等同直接调用 Hive，磁盘格式不变。
/// 桌面：用钥匙串里的主钥加密全部 box。**D4a 实现之前桌面也是直通，数据是明文**，
/// 只能用于开发，不能发布。
///
/// D4a 注意：Hive 用错误的钥（或用钥打开明文 box）时不会报错，而是当成文件损坏把
/// 内容截断。所以主钥缺失且已有 box 文件时，必须在打开任何 box 之前就抛错。
class LocalStore {
  LocalStore._();

  /// 测试里替换 [init] 的行为，用完还原成 null。
  @visibleForTesting
  static Future<void> Function()? debugInit;

  /// 在 Hive.initFlutter() 之后、打开任何 box 之前调用；失败后可以再次调用重试。
  /// 手机：什么都不做。桌面：从钥匙串取主钥，没有且本机没有任何 box 文件时生成并写入。
  /// 失败一律抛 [LocalStoreUnavailable]，不返回空钥、不退回明文。
  static Future<void> init() async {
    final override = debugInit;
    if (override != null) return override();
    // D4a：桌面在这里取主钥。
  }

  /// 手机恒为 null。
  static HiveCipher? get cipher => null;

  /// 等同 Hive.openBox，带上 [cipher]。
  static Future<Box<T>> openBox<T>(String name) =>
      Hive.openBox<T>(name, encryptionCipher: cipher);

  /// 桌面主动登出、被其他设备移除时调用（方案 3.3）：关闭并删除 settingsBox 以外的
  /// 全部 box 文件（含密钥）和解密缓存目录，保留钥匙串里的主钥。手机不得调用。
  /// 没删干净要抛错，不能让调用方以为已经清除。
  static Future<void> wipeAllExceptSettings() async {
    // 实现之前必须报错：静默返回会让人以为密钥已经删掉。
    throw UnimplementedError('LocalStore.wipeAllExceptSettings: D4a');
  }

  /// 只给错误页的「清除本机数据并重新登录」用，用户二次确认之后调用，此时没有打开
  /// 任何 box。删除**全部** box 文件（settingsBox 也是旧钥加密的，留着就仍打不开，
  /// [init] 也不会生成新钥）和解密缓存目录。不在这里生成新钥，由之后的 [init] 处理。
  /// 没删干净要抛错。
  static Future<void> wipeAll() async {
    throw UnimplementedError('LocalStore.wipeAll: D4a');
  }
}
