// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../utils/debug_log_buffer.dart';
import '../e2ee/e2ee_exceptions.dart';
import '../e2ee/e2ee_primitives.dart';
import '../identity_record_sync_service.dart';
import '../key_migration/key_migration_service.dart';
import 'pairing_api.dart';
import 'pairing_codec.dart';
import 'pairing_local.dart';
import 'pairing_run.dart';

enum PairingReceiverStage {
  /// 正在建会话。
  creating,

  /// 显示二维码，等旧设备扫。
  showingCode,

  /// 已拿到密文，正在解密和核对。
  verifying,

  /// 等用户输入旧设备上显示的短码。
  enterCode,

  /// 短码正确，正在写入本机。
  importing,

  /// 已写入本机，接下来由页面去换正式会话。
  imported,

  /// 会话已作废，本机没有写入，[PairingReceiver.errorKey] 是原因。
  failed,
}

/// 新设备一侧的扫码授权（规格 6.5 的 N）。
///
/// 临时私钥、随机秘密、解开的载荷只在内存里，会话结束就清掉。
class PairingReceiver extends ChangeNotifier {
  PairingReceiver({
    PairingApi api = const PairingApi(),
    PairingLocal local = const PairingLocal(),
    DateTime Function() now = DateTime.now,
    Duration pollInterval = const Duration(seconds: 2),
  })  : _api = api,
        _local = local,
        _now = now,
        _pollInterval = pollInterval;

  /// 二维码的有效时长，也是拿到密文后留给用户输入短码的时长。
  static const Duration sessionTtl = Duration(seconds: 120);

  /// 会话比预定时间早这么多就没了，说明是被作废的，不是到期。
  static const Duration _expiryTolerance = Duration(seconds: 10);
  static const Duration _completeTimeout = Duration(seconds: 5);
  static const int _completeAttempts = 3;

  final PairingApi _api;
  final PairingLocal _local;
  final DateTime Function() _now;
  final Duration _pollInterval;
  final _logger = createLogger();

  PairingReceiverStage _stage = PairingReceiverStage.creating;
  PairingReceiverStage get stage => _stage;

  String? _errorKey;
  String? get errorKey => _errorKey;

  /// 二维码内容，只在 [PairingReceiverStage.showingCode] 时有。
  String? _qr;
  String? get qr => _qr;

  PairingRun? _run;
  String? _sessionId;
  Uint8List? _ephemeralPrivateKey;
  Uint8List? _secret;
  PairingKeys? _keys;
  PairingPayload? _payload;
  String? _shortCode;

  /// 服务器还没收到密文的最晚时刻，按本机发出请求的时间算。
  late DateTime _lastWaiting;
  DateTime? _codeDeadline;
  bool _suspended = false;
  bool _disposed = false;

  /// 建新会话。之前的会话作废。
  Future<void> start() async {
    if (_disposed || _stage == PairingReceiverStage.importing) return;
    _suspended = false;
    _abandon();
    final userId = _local.userId;
    if (userId == null) return _fail('md_pair_failed');
    final run = _run = PairingRun(
        userId: userId,
        currentUserId: () => _local.userId,
        now: _now,
        pollInterval: _pollInterval);
    _setStage(PairingReceiverStage.creating);
    try {
      await _serve(run);
    } on PairingStopped {
      _endIfAccountChanged(run);
    } catch (e) {
      if (!identical(_run, run)) return;
      _logger.w('扫码授权中止: ${e.runtimeType}');
      _abandon();
      _fail(_errorKeyOf(e));
    }
  }

  static String _errorKeyOf(Object error) => switch (error) {
        _PairingFailure(:final key) => key,
        PairingApiException(code: PairingApiException.codeTooFrequent) =>
          'md_pair_too_frequent',
        PairingApiException(code: PairingApiException.codePasswordNotSet) =>
          'md_pair_need_password',
        PairingApiException(code: PairingApiException.codeNotFound) =>
          'md_pair_expired',
        _ => 'md_pair_failed',
      };

  Future<void> _serve(PairingRun run) async {
    while (true) {
      final delivery = await _offer(run);
      if (delivery != null) return _verify(run, delivery);
      // 到期没人扫：换一张新码（新会话、新密钥）
      _wipe();
      _setStage(PairingReceiverStage.creating);
    }
  }

  /// 建会话、显示二维码、等密文。到期返回 null。
  Future<({Uint8List ephemeralPublicKey, Uint8List ciphertext})?> _offer(
      PairingRun run) async {
    // 从发请求前开始计时，保证本机不会比服务器更晚过期
    _lastWaiting = _now();
    final deadline = _lastWaiting.add(sessionTtl);
    final id = (await run.guard(_api.createSession()))['pairing_id'];
    if (!isValidPairingId(id)) throw const PairingNetworkException();
    _sessionId = id as String;
    final privateKey = _ephemeralPrivateKey = randomBytes(32);
    final secret = _secret = randomBytes(32);
    _qr = PairingQr(
      userId: run.userId,
      pairingId: id,
      ephemeralPublicKey: await run.guard(x25519PublicKey(privateKey)),
      secret: secret,
    ).encode();
    _setStage(PairingReceiverStage.showingCode);

    while (_now().isBefore(deadline)) {
      await run.wait(_pollInterval);
      final Map<String, dynamic> session;
      final askedAt = _now();
      try {
        session = await run.guard(_api.getSession(id));
      } on PairingNetworkException {
        continue;
      } on PairingApiException catch (e) {
        if (e.code == PairingApiException.codeNotFound &&
            _now().isAfter(deadline.subtract(_expiryTolerance))) {
          return null;
        }
        rethrow;
      }
      if (session['status'] == 'waiting') {
        _lastWaiting = askedAt;
        continue;
      }
      // 还没交出随机数，状态只可能是 delivered
      if (session['status'] != 'delivered') {
        throw const _PairingFailure('md_pair_failed');
      }
      try {
        return (
          ephemeralPublicKey: strictBase64Decode(
              session['eph_pub_o'] as String? ?? '', 'eph_pub_o'),
          ciphertext: strictBase64Decode(
              session['ciphertext'] as String? ?? '', 'ciphertext'),
        );
      } on Object {
        throw const _PairingFailure('md_pair_decrypt_failed');
      }
    }
    return null;
  }

  /// 解密并核对载荷，都通过才交出随机数、让用户输入短码。
  Future<void> _verify(PairingRun run,
      ({Uint8List ephemeralPublicKey, Uint8List ciphertext}) delivery) async {
    // 服务器从收到密文起计时，那一刻不早于上一次答复 waiting；断网后才取到时，
    // 从现在起算会比服务器晚
    final deadline = _codeDeadline = _lastWaiting.add(sessionTtl);
    final id = _sessionId!;
    _qr = null;
    _setStage(PairingReceiverStage.verifying);

    // 指纹在握手记录里，要先知道服务器当前的指纹才能派生密钥
    final fingerprint = await run.retry(deadline, () async {
      try {
        return await _local.serverFingerprint();
      } catch (_) {
        throw const PairingNetworkException();
      }
    });
    if (fingerprint == null) throw const _PairingFailure('md_pair_mismatch');

    final PairingPayload payload;
    try {
      final keys = await PairingKeys.derive(
        privateKey: _ephemeralPrivateKey!,
        remotePublicKey: delivery.ephemeralPublicKey,
        secret: _secret!,
        transcript: pairingTranscript(
          userId: run.userId,
          pairingId: id,
          newDevicePublicKey:
              await run.guard(x25519PublicKey(_ephemeralPrivateKey!)),
          oldDevicePublicKey: delivery.ephemeralPublicKey,
          identityFingerprint: fingerprint,
        ),
      );
      if (!run.active) keys.wipe(); // 派生期间停止了，_wipe 清不到它
      run.check();
      _keys = keys;
      _wipeEphemeral(); // 之后只用派生出来的密钥
      final plaintext = await keys.open(delivery.ciphertext);
      try {
        run.check();
        payload = _payload = PairingPayload.decode(plaintext);
      } finally {
        plaintext.fillRange(0, plaintext.length, 0);
      }
      IdentityRecordsExport.fromJson(payload.records); // 格式不对就不用往下走了
    } on E2eeException {
      throw const _PairingFailure('md_pair_decrypt_failed');
    }
    if (!await run.guard(payload.isConsistent(run.userId)) ||
        payload.fingerprint != fingerprint) {
      throw const _PairingFailure('md_pair_mismatch');
    }

    // 密文已经固定，这时才产生随机数；重试时必须是同一个
    final nonce = randomBytes(kPairingNonceLength);
    _shortCode = _keys!.shortCode(delivery.ciphertext, nonce);
    await _sendNonce(run, id, nonce, deadline);
    _setStage(PairingReceiverStage.enterCode);

    while (_stage == PairingReceiverStage.enterCode) {
      final left = deadline.difference(_now());
      if (left <= Duration.zero) throw const _PairingFailure('md_pair_expired');
      await run.wait(left < _pollInterval ? left : _pollInterval);
    }
  }

  Future<void> _sendNonce(
      PairingRun run, String id, Uint8List nonce, DateTime deadline) async {
    var attempts = 0;
    try {
      await run.retry(deadline, () {
        attempts++;
        return _api.received(id, nonce);
      });
    } on PairingApiException catch (e) {
      // 上一次其实已经成功，只是没收到答复。服务器要是在这里说谎，
      // 旧设备拿到的随机数就不是这个，短码对不上
      if (e.code != PairingApiException.codeStateInvalid || attempts < 2) {
        rethrow;
      }
      final session = await run.retry(deadline, () => _api.getSession(id));
      if (session['status'] != 'acknowledged') rethrow;
    }
  }

  /// 用户输入的短码。输错就作废整个会话，不能重试。
  /// 不是 6 位数字时返回 false，不算一次尝试。
  Future<bool> submitCode(String input) async {
    if (!RegExp(r'^[0-9]{6}$').hasMatch(input)) return false;
    final run = _run;
    if (_stage != PairingReceiverStage.enterCode || run == null) return true;
    if (!run.active) {
      _endIfAccountChanged(run);
      return true;
    }
    if (!_now().isBefore(_codeDeadline!)) {
      _abandon();
      _fail('md_pair_expired');
      return true;
    }
    if (!constantTimeEquals(input.codeUnits, _shortCode!.codeUnits)) {
      _abandon();
      _fail('md_pair_code_wrong');
      return true;
    }
    _shortCode = null;
    _setStage(PairingReceiverStage.importing);
    await _import(run);
    return true;
  }

  Future<void> _import(PairingRun run) async {
    final id = _sessionId!;
    try {
      await _local.importPayload(
        _payload!,
        userId: run.userId,
        fetchServerFingerprint: () =>
            run.retry(_codeDeadline!, () async {
          try {
            return await _local.serverFingerprint();
          } catch (_) {
            throw const PairingNetworkException();
          }
        }),
      );
    } catch (e) {
      _logger.w('扫码授权写入本机失败: ${e.runtimeType}');
      _abandon();
      _fail(e is ImportRejectedException &&
              e.reason != ImportRejectionReason.serverUnreachable
          ? 'md_pair_mismatch'
          : 'md_pair_failed');
      return;
    }
    // 已经写入：下面不论成败都算导入成功
    final confirmation = _keys!.confirmation();
    _sessionId = null;
    _wipe();
    for (var i = 0; i < _completeAttempts && run.active; i++) {
      try {
        await _api.complete(id, confirmation).timeout(_completeTimeout);
        break;
      } on PairingApiException {
        break;
      } catch (_) {
        // 没有答复，再试
      }
    }
    run.stop();
    if (identical(_run, run)) _run = null;
    _setStage(PairingReceiverStage.imported);
  }

  /// App 切到后台。等待扫码和核对期间作废；输入短码时不作废，用户可能要去
  /// 另一台设备看数字。
  void onBackground() {
    if (_stage != PairingReceiverStage.creating &&
        _stage != PairingReceiverStage.showingCode &&
        _stage != PairingReceiverStage.verifying) {
      return;
    }
    _suspended = true;
    _abandon();
    _setStage(PairingReceiverStage.creating);
  }

  /// 回到前台：刚才作废了就换一张新码；在后台期间过期的立即结束。
  void onForeground() {
    if (_suspended) {
      start();
    } else if (_stage == PairingReceiverStage.enterCode &&
        !_now().isBefore(_codeDeadline!)) {
      _abandon();
      _fail('md_pair_expired');
    }
  }

  void _endIfAccountChanged(PairingRun run) {
    // 正在写入时不能清掉载荷，否则写进去的是全零的私钥；由 _import 自己收尾
    if (!identical(_run, run) ||
        _disposed ||
        _stage == PairingReceiverStage.importing) {
      return;
    }
    _abandon();
    _fail('md_pair_failed');
  }

  /// 停掉当前会话、清掉密钥，并尽力通知服务器作废。
  void _abandon() {
    final run = _run;
    final id = _sessionId;
    // 换了账号就不能通知：那会用新账号的 token 发请求
    if (id != null && run != null && run.active) {
      unawaited(_cancelQuietly(id));
    }
    run?.stop();
    _run = null;
    _wipe();
  }

  Future<void> _cancelQuietly(String id) async {
    try {
      await _api.cancel(id);
    } catch (_) {
      // 服务器上到期会自己删
    }
  }

  void _wipeEphemeral() {
    _ephemeralPrivateKey?.fillRange(0, 32, 0);
    _secret?.fillRange(0, 32, 0);
    _ephemeralPrivateKey = null;
    _secret = null;
  }

  void _wipe() {
    _wipeEphemeral();
    _keys?.wipe();
    _payload?.wipe();
    _keys = null;
    _payload = null;
    _shortCode = null;
    _qr = null;
    _sessionId = null;
  }

  void _fail(String key) {
    _errorKey = key;
    _setStage(PairingReceiverStage.failed);
  }

  void _setStage(PairingReceiverStage stage) {
    _stage = stage;
    if (stage != PairingReceiverStage.failed) _errorKey = null;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    // 正在写入时不能清掉载荷，写完会自己清
    if (_stage != PairingReceiverStage.importing) _abandon();
    super.dispose();
  }
}

class _PairingFailure implements Exception {
  const _PairingFailure(this.key);
  final String key;
}
