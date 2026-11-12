/// 登录闸门（ADR 0002）：换机登录后先问「要不要从旧手机迁移」，问完才生成身份钥。
///
/// 规则：
/// - 本机有钥：直接放行。
/// - 本机无钥 + 注册：生成并上传（新账号没有旧手机）。
/// - 本机无钥 + 登录 / 冷启动：写「待迁移」标记，停在询问页，不生成、不上传。
///   只有用户在询问页选「不迁移」才生成。
///
/// 「待迁移」标记与本机钥同时存在（被杀在中途）时，按「上传未完成」标记区分：
/// - 有上传标记：钥是选「不迁移」后新生成的，重传即可。上传标记与钥一次写入，见
///   [SignalProtocolService.initializeKeys]。
/// - 没有上传标记：钥是迁移导入的，导入写盘前刚核对过服务器指纹（S3），直接清标记。
///
/// 不引用界面代码，网络动作由调用方注入，便于单测。
library;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hive/hive.dart';

import '../../config/app_config.dart';
import '../signal_protocol_service.dart';

enum KeyGateResult {
  /// 本机有钥，WS、首页可以开始工作。
  ready,

  /// 停在询问页，等用户选择。
  needsMigrationPrompt,
}

class IdentityKeyGate {
  IdentityKeyGate({
    SignalProtocolService? signal,
    Future<void> Function({required bool allowGenerate})? uploadKeys,
  })  : _signal = signal ?? SignalProtocolService(),
        _uploadKeysOverride = uploadKeys;

  final SignalProtocolService _signal;
  final Future<void> Function({required bool allowGenerate})?
      _uploadKeysOverride;

  static const String _migrationPendingSuffix = 'migration_pending';

  Future<void> _uploadKeys({required bool allowGenerate}) {
    final override = _uploadKeysOverride;
    if (override != null) return override(allowGenerate: allowGenerate);
    return _signal.initializeKeys(
        deviceId: AppConfig.defaultDeviceId, allowGenerate: allowGenerate);
  }

  String get _migrationPendingKey =>
      '${_signal.keyStoragePrefix}$_migrationPendingSuffix';

  Box get _box => Hive.box(AppConfig.keysBox);

  /// 当前账号是否停在「待迁移」（询问页还没答完）。
  bool get migrationPending {
    _requireInitialized();
    return _box.get(_migrationPendingKey) == true;
  }

  void _requireInitialized() {
    if (_signal.currentUserId == null) {
      throw StateError('SignalProtocolService 未初始化');
    }
  }

  /// 登录或注册成功后调用（[SignalProtocolService.initialize] 已调用）。
  ///
  /// - 本机有钥：清「待迁移」标记，后台重传公钥和 PreKeys（与改动前登录行为一致，
  ///   失败只记日志），立即返回 [KeyGateResult.ready]。
  /// - 注册且无钥：等生成和上传完成再返回 ready，保证进首页、连 WS 时钥已就绪。
  ///   上传失败但钥已落盘时照样放行（标记留着，冷启动重传）；钥都没生成出来就抛错。
  /// - 登录且无钥：写「待迁移」标记，返回 [KeyGateResult.needsMigrationPrompt]。
  Future<KeyGateResult> afterAuth({
    required bool isRegistration,
    void Function(Object error)? onBackgroundUploadError,
  }) async {
    _requireInitialized();
    if (_signal.hasIdentityKey()) {
      await _box.delete(_migrationPendingKey);
      _uploadKeys(allowGenerate: false).catchError((Object e) {
        onBackgroundUploadError?.call(e);
      });
      return KeyGateResult.ready;
    }
    if (isRegistration) {
      await _generateAndUpload();
      return KeyGateResult.ready;
    }
    await _box.put(_migrationPendingKey, true);
    return KeyGateResult.needsMigrationPrompt;
  }

  /// 冷启动、已登录时调用（[SignalProtocolService.initialize] 已调用）。
  ///
  /// 本机有钥：不弹询问、不上传（老用户升级后的常态）；只有「上传未完成」时后台重传。
  /// 本机无钥：写「待迁移」标记，回询问页。
  Future<KeyGateResult> onColdStart({
    void Function(Object error)? onBackgroundUploadError,
  }) async {
    _requireInitialized();
    if (_signal.hasIdentityKey()) {
      // 有上传标记 = 选「不迁移」后新生成的钥，重传；没有 = 导入的钥。两种都清待迁移标记
      await _box.delete(_migrationPendingKey);
      if (_signal.identityKeyUploadPending) {
        _uploadKeys(allowGenerate: false).catchError((Object e) {
          onBackgroundUploadError?.call(e);
        });
      }
      return KeyGateResult.ready;
    }
    await _box.put(_migrationPendingKey, true);
    return KeyGateResult.needsMigrationPrompt;
  }

  /// 询问页选「不迁移」：生成新钥并上传，成功落盘后清「待迁移」标记。
  ///
  /// 上传失败但钥已落盘：不抛错（冷启动会重传）。钥没生成出来：抛错，标记保留。
  Future<void> declineMigration() async {
    _requireInitialized();
    await _generateAndUpload();
    await _box.delete(_migrationPendingKey);
  }

  /// 迁移导入成功后调用：本机已有导入的钥，清「待迁移」标记。
  ///
  /// 本机没有钥时抛 [StateError]（导入没成功，不能放行）。导入不上传公钥
  /// （载荷指纹本来就等于服务器指纹），也不写上传标记，冷启动按「导入的钥」处理。
  Future<void> completeMigration() async {
    _requireInitialized();
    if (!_signal.hasIdentityKey()) {
      throw StateError('本机没有身份钥，迁移没有完成');
    }
    await _box.delete(_migrationPendingKey);
  }

  Future<void> _generateAndUpload() async {
    try {
      await _uploadKeys(allowGenerate: true);
    } catch (_) {
      if (_signal.hasIdentityKey()) return; // 钥已落盘，只是没传上去
      rethrow;
    }
  }

  @visibleForTesting
  String get debugMigrationPendingKey => _migrationPendingKey;
}
