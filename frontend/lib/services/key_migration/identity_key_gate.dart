// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 登录闸门（ADR 0002）：换机登录后先问「要不要从旧手机迁移」，问完才生成身份钥；
/// 本机有钥时与服务器比对指纹，不一致就停在说明页，绝不自动覆盖服务器上的公钥。
///
/// 判断顺序（登录、冷启动、WebSocket 连上时都一样）：
/// 1. 本机无钥：注册直接生成并上传；否则归档钥的指纹等于服务器指纹就恢复它，
///    不等就写「待迁移」标记，停在询问页。
/// 2. 有「待上传」标记：
///    - 普通上传：按保存的期望指纹重传，返回冲突按不一致处理。
///    - 重置：要密码，不能自动重传。先查服务器指纹：已是本机这把（响应丢失）就清标记；
///      仍是保存的期望指纹，或查不到，停在输入密码页；变成别的按不一致处理。
///    - 旧版本留下的标记（不知道期望指纹）：按第 3 步比对，不直接上传。
/// 3. 比对指纹：相同放行；服务器没有钥就上传（期望指纹为空串）；不同按不一致处理；
///    查不到就维持上次的结论（没有记录过不一致则放行），连上网后再查。
///
/// 以上结论是放行、而当前会话待授权时，再走一次挑战换成正式会话
/// （docs/multi-device-implementation.md 1.5、6.7）：通过才放行；被拒按不一致处理；
/// 没有结论停在「正在验证设备」页。
///
/// 不引用界面代码，网络动作由 [IdentityGateNetwork] 注入，便于单测。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hive/hive.dart';

import '../../config/app_config.dart';
import '../auth_service.dart';
import '../device_activation.dart';
import '../device_identity.dart';
import '../key_service.dart';
import '../signal_protocol_service.dart';
import 'key_migration_service.dart';

enum KeyGateResult {
  /// 本机的钥可用，WS、首页可以开始工作。
  ready,

  /// 停在询问页，等用户选择迁移或重置身份。
  needsMigrationPrompt,

  /// 服务器当前的钥不是本机这把：进说明页，只能看本机历史。
  identityMismatch,

  /// 需要登录密码才能完成重置身份：进重置页。
  needsResetPassword,

  /// 本机有钥、会话待授权，挑战还没有结论：停在「正在验证设备」页，可以重试。
  needsActivation,
}

/// 查不到服务器当前的身份钥。不能当成「服务器没有钥」。
class IdentityServerUnreachableException implements Exception {
  const IdentityServerUnreachableException();

  @override
  String toString() => 'Identity key status unavailable';
}

/// `/keys/status` 里闸门用到的部分。
class IdentityServerStatus {
  /// 服务器当前的指纹，null 表示服务器上没有钥。
  final String? fingerprint;

  /// PreKey 不足或签名 PreKey 缺失、过期，需要补。
  final bool needsPreKeys;

  const IdentityServerStatus({this.fingerprint, this.needsPreKeys = false});
}

/// 重置成功后服务器签发的新 token（旧的已全部作废）。
class IdentityUploadTokens {
  final String token;
  final String refreshToken;

  const IdentityUploadTokens(
      {required this.token, required this.refreshToken});
}

/// 闸门用到的网络动作和登录态，测试里换成假实现。
class IdentityGateNetwork {
  const IdentityGateNetwork();

  /// 查不到（网络、接口出错、后端缺字段）时抛异常。
  Future<IdentityServerStatus> fetchStatus() async {
    final status =
        await KeyService().getKeyStatus(deviceId: AppConfig.defaultDeviceId);
    return IdentityServerStatus(
      fingerprint: KeyMigrationService.parseServerFingerprint(status),
      needsPreKeys: status['need_prekey_refill'] == true ||
          status['has_signed_prekey'] == false ||
          status['signed_prekey_expired'] == true,
    );
  }

  /// 上传身份公钥，失败抛 [IdentityKeyUploadException]。重置成功时返回新 token。
  Future<IdentityUploadTokens?> uploadIdentityKey({
    required List<int> publicKey,
    required String expectedFingerprint,
    required bool reset,
    String? password,
  }) async {
    final data = await KeyService().uploadIdentityKey(
      deviceId: AppConfig.defaultDeviceId,
      registrationId: DateTime.now().millisecondsSinceEpoch % 16383 + 1,
      identityKey: base64Encode(publicKey),
      expectedFingerprint: expectedFingerprint,
      resetIdentity: reset,
      password: password,
    );
    final token = data['token'];
    final refreshToken = data['refresh_token'];
    if (token is! String || token.isEmpty) return null;
    if (refreshToken is! String || refreshToken.isEmpty) return null;
    return IdentityUploadTokens(token: token, refreshToken: refreshToken);
  }

  Future<void> uploadPreKeys() => SignalProtocolService()
      .uploadPreKeys(deviceId: AppConfig.defaultDeviceId);

  /// 当前登录态所属的用户，未登录为 null。
  int? get sessionUserId {
    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');
    if (token == null || token.toString().isEmpty) return null;
    // Hive 里可能是 int、double 或字符串，见 AuthService.getCurrentUserId
    return num.tryParse(box.get('user_id').toString())?.toInt();
  }

  /// 一次写入两个 token：只换掉一个的话，下次续期会用已作废的 refresh token。
  /// 重置成功后服务器签发的一律是正式会话。
  Future<void> saveTokens(IdentityUploadTokens tokens) => AuthSession.save(
        token: tokens.token,
        refreshToken: tokens.refreshToken,
        authState: AuthSession.stateFull,
      );

  /// 升级前登录的换成带设备号的会话，不需要换时立即返回。不抛异常。
  Future<void> upgradeSession() => AuthService().ensureDeviceSession();

  /// 当前会话是不是待授权。
  bool get sessionPending => !AuthSession.isAuthorized;

  /// 走一次挑战，把待授权会话换成正式的。
  Future<DeviceActivationResult> activateDevice() =>
      DeviceActivation().activate();

  /// 核对设备号是不是本机的。数据来自另一台手机的备份时会清掉登录态。
  Future<void> verifyInstall() async {
    if (DeviceIdentity.deviceType != null) await DeviceIdentity.installId();
  }

  /// 启动 WebSocket、通话和设备上报。
  Future<void> startNetworkServices() =>
      AuthService().startPostLoginNetworkServices();
}

class IdentityKeyGate {
  IdentityKeyGate({
    SignalProtocolService? signal,
    IdentityGateNetwork network = const IdentityGateNetwork(),
  })  : _signal = signal ?? SignalProtocolService(),
        _network = network;

  final SignalProtocolService _signal;
  final IdentityGateNetwork _network;

  static const String _migrationPendingSuffix = 'migration_pending';

  /// 登录和冷启动时界面在等结果，不能等满 Dio 的 30 秒；超时按网络失败处理。
  static const Duration _startupTimeout = Duration(seconds: 5);

  /// 闸门操作逐个执行：否则重连时的比对可能拿着重置前的服务器指纹，
  /// 把刚重置好的新钥误判成不一致。
  static Future<void> _tail = Future.value();

  /// 本次启动已经补过 PreKey 的账号。后端按编号去重、已用过的编号也跳过，
  /// 重传同一批编号后仍会报「需要补」，不限次数的话每次连上 WS 都会重传一整批。
  static final Set<int> _preKeysRefilled = {};

  /// 界面测试每条用例一个假时钟，上一条留下的队尾不会再执行，要重新开始。
  @visibleForTesting
  static void debugResetQueue() => _tail = Future.value();

  static Future<T> _serialized<T>(Future<T> Function() action) {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return previous.then((_) => action()).whenComplete(done.complete);
  }

  String get _migrationPendingKey =>
      '${_signal.keyStoragePrefix}$_migrationPendingSuffix';

  Box get _box => Hive.box(AppConfig.keysBox);

  /// 当前账号是否停在「待迁移」（询问页还没答完）。
  bool get migrationPending {
    _requireInitialized();
    return _box.get(_migrationPendingKey) == true;
  }

  int _requireInitialized() {
    final userId = _signal.currentUserId;
    if (userId == null) {
      throw StateError('SignalProtocolService 未初始化');
    }
    return userId;
  }

  /// 网络请求用的是当前登录态的 token：必须仍是 [userId]，
  /// 否则会把这个账号的公钥传到（或把 token 写进）另一个账号。
  void _requireSession(int userId) {
    if (_signal.currentUserId != userId || _network.sessionUserId != userId) {
      throw const IdentityAccountChangedException();
    }
  }

  /// 登录或注册成功后调用（[SignalProtocolService.initialize] 已调用）。
  ///
  /// 注册且无钥：等生成和上传完成再返回，保证进首页、连 WS 时钥已就绪。
  /// 上传失败但钥已落盘时照样放行（标记留着，连上 WS 时重传）；钥都没生成出来就抛错。
  Future<KeyGateResult> afterAuth({
    required bool isRegistration,
    void Function(Object error)? onBackgroundError,
  }) {
    final userId = _requireInitialized();
    return _serialized(() async => _activateIfPending(
        userId,
        await _evaluate(userId,
            isRegistration: isRegistration, onError: onBackgroundError)));
  }

  /// 冷启动、已登录时调用（[SignalProtocolService.initialize] 已调用）。
  /// 「正在验证设备」页的重试也用它。
  Future<KeyGateResult> onColdStart({
    void Function(Object error)? onBackgroundError,
  }) {
    final userId = _requireInitialized();
    return _serialized(() async {
      await _network.verifyInstall();
      _requireSession(userId);
      await _upgradeSession(userId);
      return _activateIfPending(
          userId, await _evaluate(userId, onError: onBackgroundError));
    });
  }

  /// WebSocket 每次连上时调用（含首次：离线冷启动放行后，联网才有机会比对）。
  /// 服务器说这台设备待授权（2204）时也调用。那时 WebSocket 已断开，挑战通过后
  /// 由这里重新启动网络服务，调用方停在原来的页面。
  Future<KeyGateResult> onConnected({
    void Function(Object error)? onBackgroundError,
  }) {
    final userId = _requireInitialized();
    return _serialized(() async {
      _requireSession(userId);
      await _upgradeSession(userId);
      final wasPending = _network.sessionPending;
      final result = await _activateIfPending(
          userId, await _evaluate(userId, onError: onBackgroundError));
      if (wasPending && result == KeyGateResult.ready) {
        // 不能等：连上后又会调 onConnected，要等本次闸门操作结束
        unawaited(_network
            .startNetworkServices()
            .catchError((Object e) => onBackgroundError?.call(e)));
      }
      return result;
    });
  }

  /// 在比对指纹之前换证：旧 token 查不了指纹。换不了（断网）时照旧按本机记录判断，下次再换。
  Future<void> _upgradeSession(int userId) async {
    await _network.upgradeSession().timeout(_startupTimeout, onTimeout: () {});
    _requireSession(userId);
  }

  /// 结论是放行、会话却待授权时走挑战。所有会返回 ready 的入口都要经过这里。
  Future<KeyGateResult> _activateIfPending(
      int userId, KeyGateResult result) async {
    if (result != KeyGateResult.ready || !_network.sessionPending) {
      return result;
    }
    _requireSession(userId);
    final outcome = await _network.activateDevice();
    _requireSession(userId);
    return switch (outcome) {
      DeviceActivationResult.activated => KeyGateResult.ready,
      DeviceActivationResult.rejected => await _markMismatch(userId),
      DeviceActivationResult.unavailable => KeyGateResult.needsActivation,
    };
  }

  Future<KeyGateResult> _evaluate(
    int userId, {
    bool isRegistration = false,
    void Function(Object error)? onError,
  }) async {
    if (!_signal.hasIdentityKey()) {
      await _signal.clearIdentityMarksWithoutKey(userId: userId);
      if (isRegistration) {
        return _generateAndUpload(userId, onError: onError);
      }
      if (_signal.hasArchivedIdentityKey) {
        final status = await _tryFetchStatus(userId, onError);
        if (status != null && await _restoreArchived(userId, status)) {
          return KeyGateResult.ready;
        }
      }
      await _box.put(_migrationPendingKey, true);
      return KeyGateResult.needsMigrationPrompt;
    }
    await _box.delete(_migrationPendingKey);

    final String localFingerprint;
    try {
      localFingerprint = _signal.localIdentityFingerprint()!;
    } catch (e) {
      // 本机钥损坏：不上传、不覆盖，原值留着，加解密时会报错
      onError?.call(e);
      return KeyGateResult.ready;
    }

    final pending = _signal.pendingIdentityUpload;
    final isReset = pending?.reset ?? false;
    if (pending?.expectedFingerprint != null && !isReset) {
      return _uploadPending(userId, onError: onError);
    }

    final status = await _tryFetchStatus(userId, onError);
    if (status == null) {
      return _localResult();
    }

    if (status.fingerprint == localFingerprint) {
      if (pending != null || _signal.identityMismatch) {
        await _signal.confirmIdentityKeyOnServer(
            userId: userId, localFingerprint: localFingerprint);
      }
      // 待授权时不能传 PreKey，转正后连上 WebSocket 会再比对一次，那时再补
      if (status.needsPreKeys &&
          !_network.sessionPending &&
          _preKeysRefilled.add(userId)) {
        unawaited(_uploadPreKeys(userId, onError));
      }
      return KeyGateResult.ready;
    }
    if (isReset && status.fingerprint == pending!.expectedFingerprint) {
      return KeyGateResult.needsResetPassword;
    }
    if (!isReset && status.fingerprint == null) {
      await _signal.markIdentityUploadPending(
          userId: userId, localFingerprint: localFingerprint);
      return _uploadPending(userId, onError: onError);
    }
    await _signal.markIdentityMismatch(
        userId: userId, localFingerprint: localFingerprint);
    return KeyGateResult.identityMismatch;
  }

  /// 说明页选「继续」：归档本机旧钥，返回询问页。
  /// 停留期间不一致已被清除（重连时服务器又换回本机这把）就不归档，按本机记录返回。
  Future<KeyGateResult> archiveMismatchedKey() {
    final userId = _requireInitialized();
    return _serialized(() async {
      if (!_signal.identityMismatch) {
        return _activateIfPending(userId, _localResult());
      }
      await _archiveToPrompt(userId);
      return KeyGateResult.needsMigrationPrompt;
    });
  }

  /// 重置还没完成时放弃，回到询问页改选迁移。
  ///
  /// 新钥归档而不是删除：之前的请求可能已经在服务器生效、只是响应丢了，
  /// 那样下次登录会按指纹把它恢复回来。
  Future<void> abandonReset() {
    final userId = _requireInitialized();
    return _serialized(() async {
      if (_signal.pendingIdentityUpload?.reset != true) return;
      await _archiveToPrompt(userId);
    });
  }

  Future<void> _archiveToPrompt(int userId) async {
    await _signal.archiveIdentityKey(userId: userId);
    await _box.put(_migrationPendingKey, true);
  }

  /// 询问页选「重置身份」。先查服务器当前指纹，查不到抛
  /// [IdentityServerUnreachableException]，不生成新钥。
  ///
  /// - 服务器没有钥：不算重置，不要密码，直接生成并上传。
  /// - 归档钥就是服务器当前的钥：恢复它，不用重置。
  /// - 服务器有别的钥：返回 [KeyGateResult.needsResetPassword]，此时还没生成新钥。
  Future<KeyGateResult> beginReset() {
    final userId = _requireInitialized();
    return _serialized(() async {
      await _upgradeSession(userId);
      return _activateIfPending(userId, (await _beginReset(userId)).result);
    });
  }

  Future<({KeyGateResult result, String? serverFingerprint})> _beginReset(
      int userId) async {
    if (_signal.hasIdentityKey()) {
      throw StateError('本机已有身份钥，要先归档才能重置');
    }
    final status = await _tryFetchStatus(userId, null, timeout: null);
    if (status == null) throw const IdentityServerUnreachableException();
    if (await _restoreArchived(userId, status)) {
      return (result: KeyGateResult.ready, serverFingerprint: null);
    }
    if (status.fingerprint == null) {
      return (
        result: await _generateAndUpload(userId),
        serverFingerprint: null
      );
    }
    return (
      result: KeyGateResult.needsResetPassword,
      serverFingerprint: status.fingerprint
    );
  }

  /// 用户确认重置并输入了登录密码：生成新钥（上次没完成的沿用同一把）、上传、
  /// 保存新 token、补 PreKeys。返回 ready 后调用方才连 WebSocket。
  ///
  /// 上传失败抛 [IdentityKeyUploadException]，新钥和标记都留着，可以再次调用。
  /// 返回冲突时按不一致处理，不重试。[password] 只传给上传接口。
  Future<KeyGateResult> resetIdentity(String password) {
    final userId = _requireInitialized();
    return _serialized(() async {
      await _upgradeSession(userId);
      if (_signal.pendingIdentityUpload?.reset != true ||
          !_signal.hasIdentityKey()) {
        final begin = await _beginReset(userId);
        if (begin.result != KeyGateResult.needsResetPassword) {
          return _activateIfPending(userId, begin.result);
        }
        await _signal.generateIdentityKey(
          userId: userId,
          expectedFingerprint: begin.serverFingerprint!,
          reset: true,
        );
        await _box.delete(_migrationPendingKey);
      }
      try {
        await _upload(userId, password: password);
      } on IdentityKeyUploadException catch (e) {
        if (e.code != IdentityKeyUploadException.codeConflict) rethrow;
        return _markMismatch(userId);
      }
      await _uploadPreKeys(userId, null);
      return _activateIfPending(userId, KeyGateResult.ready);
    });
  }

  /// 离线迁移或扫码授权导入成功后调用：本机已有导入的钥，清「待迁移」标记，
  /// 会话待授权时走挑战。结果交给 leaveKeyGate。
  ///
  /// 本机没有钥时抛 [StateError]（导入没成功，不能放行）。导入不上传公钥
  /// （载荷指纹本来就等于服务器指纹），也不写上传标记。
  Future<KeyGateResult> completeMigration() {
    final userId = _requireInitialized();
    return _serialized(() async {
      if (!_signal.hasIdentityKey()) {
        throw StateError('本机没有身份钥，迁移没有完成');
      }
      await _box.delete(_migrationPendingKey);
      return _activateIfPending(userId, KeyGateResult.ready);
    });
  }

  /// 服务器上没有钥：生成并上传。钥没生成出来时抛错，「待迁移」标记保留。
  Future<KeyGateResult> _generateAndUpload(int userId,
      {void Function(Object error)? onError}) async {
    await _signal.generateIdentityKey(
        userId: userId, expectedFingerprint: '', reset: false);
    await _box.delete(_migrationPendingKey);
    return _uploadPending(userId, onError: onError);
  }

  /// 按标记里的期望指纹上传（不含重置）。网络失败放行，标记留着下次重传。
  Future<KeyGateResult> _uploadPending(int userId,
      {void Function(Object error)? onError}) async {
    try {
      await _upload(userId, timeout: _startupTimeout);
    } on IdentityAccountChangedException {
      rethrow;
    } on IdentityKeyUploadException catch (e) {
      if (e.code == IdentityKeyUploadException.codeConflict) {
        return _markMismatch(userId);
      }
      onError?.call(e);
      return _localResult();
    } catch (e) {
      onError?.call(e);
      return _localResult();
    }
    unawaited(_uploadPreKeys(userId, onError));
    return KeyGateResult.ready;
  }

  /// 上传本机的钥，期望指纹和重置标志原样取自标记；成功后先存新 token 再清标记。
  Future<void> _upload(int userId,
      {String? password, Duration? timeout}) async {
    final pending = _signal.pendingIdentityUpload!;
    final localFingerprint = _signal.localIdentityFingerprint()!;
    final keyPair = await _signal.loadKeyPair();
    final publicKey = await keyPair.extractPublicKey();
    _requireSession(userId);
    var request = _network.uploadIdentityKey(
      publicKey: publicKey.bytes,
      expectedFingerprint: pending.expectedFingerprint!,
      reset: pending.reset,
      password: pending.reset ? password : null,
    );
    if (timeout != null) request = request.timeout(timeout);
    final tokens = await request;
    _requireSession(userId);
    if (tokens != null) await _network.saveTokens(tokens);
    await _signal.confirmIdentityKeyOnServer(
        userId: userId, localFingerprint: localFingerprint);
  }

  /// 不联网，只按本机记录判断。闸门异常中止时用：
  /// 重置没完成、上次记录过不一致、会话待授权的不能放行。
  KeyGateResult localResult() {
    final result = _localResult();
    return result == KeyGateResult.ready && _network.sessionPending
        ? KeyGateResult.needsActivation
        : result;
  }

  /// 只看钥，不看会话是否待授权。
  KeyGateResult _localResult() {
    if (!_signal.hasIdentityKey()) return KeyGateResult.needsMigrationPrompt;
    if (_signal.identityMismatch) return KeyGateResult.identityMismatch;
    if (_signal.pendingIdentityUpload?.reset ?? false) {
      return KeyGateResult.needsResetPassword;
    }
    return KeyGateResult.ready;
  }

  Future<KeyGateResult> _markMismatch(int userId) async {
    await _signal.markIdentityMismatch(
        userId: userId,
        localFingerprint: _signal.localIdentityFingerprint()!);
    return KeyGateResult.identityMismatch;
  }

  Future<bool> _restoreArchived(
      int userId, IdentityServerStatus status) async {
    final fingerprint = status.fingerprint;
    if (fingerprint == null) return false;
    final restored = await _signal.restoreArchivedIdentityKey(
        userId: userId, fingerprint: fingerprint);
    if (restored) await _box.delete(_migrationPendingKey);
    return restored;
  }

  /// 查服务器状态，失败返回 null。账号变了抛 [IdentityAccountChangedException]。
  Future<IdentityServerStatus?> _tryFetchStatus(
    int userId,
    void Function(Object error)? onError, {
    Duration? timeout = _startupTimeout,
  }) async {
    _requireSession(userId);
    IdentityServerStatus? status;
    try {
      final request = _network.fetchStatus();
      status = await (timeout == null ? request : request.timeout(timeout));
    } catch (e) {
      onError?.call(e);
    }
    _requireSession(userId);
    return status;
  }

  /// 补 PreKeys。失败不影响身份钥的结论，下次比对时按需再补。
  Future<void> _uploadPreKeys(
      int userId, void Function(Object error)? onError) async {
    try {
      _requireSession(userId);
      await _network.uploadPreKeys();
    } catch (e) {
      onError?.call(e);
    }
  }

  @visibleForTesting
  String get debugMigrationPendingKey => _migrationPendingKey;
}
