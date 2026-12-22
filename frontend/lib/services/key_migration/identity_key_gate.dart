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
/// 不引用界面代码，网络动作由 [IdentityGateNetwork] 注入，便于单测。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hive/hive.dart';

import '../../config/app_config.dart';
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
  Future<void> saveTokens(IdentityUploadTokens tokens) =>
      Hive.box(AppConfig.userBox).putAll({
        'token': tokens.token,
        'refresh_token': tokens.refreshToken,
      });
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
    return _serialized(() async {
      // 联系人可能换过钥：重新登录后不沿用旧的会话密钥缓存
      await _signal.invalidateIdentityKeyCaches();
      return _evaluate(userId,
          isRegistration: isRegistration, onError: onBackgroundError);
    });
  }

  /// 冷启动、已登录时调用（[SignalProtocolService.initialize] 已调用）。
  Future<KeyGateResult> onColdStart({
    void Function(Object error)? onBackgroundError,
  }) {
    final userId = _requireInitialized();
    return _serialized(() => _evaluate(userId, onError: onBackgroundError));
  }

  /// WebSocket 每次连上时调用（含首次：离线冷启动放行后，联网才有机会比对）。
  Future<KeyGateResult> onConnected({
    void Function(Object error)? onBackgroundError,
  }) {
    final userId = _requireInitialized();
    return _serialized(() async {
      _requireSession(userId);
      return _evaluate(userId, onError: onBackgroundError);
    });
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
      return localResult();
    }

    if (status.fingerprint == localFingerprint) {
      if (pending != null || _signal.identityMismatch) {
        await _signal.confirmIdentityKeyOnServer(
            userId: userId, localFingerprint: localFingerprint);
      }
      if (status.needsPreKeys && _preKeysRefilled.add(userId)) {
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

  /// 说明页选「继续」：归档本机旧钥，回到询问页。
  Future<void> archiveMismatchedKey() {
    final userId = _requireInitialized();
    return _serialized(() async {
      if (!_signal.identityMismatch) {
        throw StateError('本机身份钥与服务器一致，不需要归档');
      }
      await _archiveToPrompt(userId);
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
    return _serialized(() async => (await _beginReset(userId)).result);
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
      if (_signal.pendingIdentityUpload?.reset != true ||
          !_signal.hasIdentityKey()) {
        final begin = await _beginReset(userId);
        if (begin.result != KeyGateResult.needsResetPassword) {
          return begin.result;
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
      return KeyGateResult.ready;
    });
  }

  /// 迁移导入成功后调用：本机已有导入的钥，清「待迁移」标记。
  ///
  /// 本机没有钥时抛 [StateError]（导入没成功，不能放行）。导入不上传公钥
  /// （载荷指纹本来就等于服务器指纹），也不写上传标记。
  Future<void> completeMigration() async {
    _requireInitialized();
    if (!_signal.hasIdentityKey()) {
      throw StateError('本机没有身份钥，迁移没有完成');
    }
    await _box.delete(_migrationPendingKey);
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
      return localResult();
    } catch (e) {
      onError?.call(e);
      return localResult();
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

  /// 不联网，只按本机记录判断。没能比对出结论时用：
  /// 重置没完成、上次记录过不一致的不能放行。
  KeyGateResult localResult() {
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
