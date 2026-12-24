// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../utils/debug_log_buffer.dart';
import '../e2ee/e2ee_exceptions.dart';
import '../e2ee/e2ee_primitives.dart';
import 'pairing_api.dart';
import 'pairing_codec.dart';
import 'pairing_local.dart';
import 'pairing_run.dart';

enum PairingSenderStage {
  /// 等待扫码。[PairingSender.errorKey] 不为空时是上一个码的问题。
  scanning,

  /// 正在向服务器查新设备的信息。
  checking,

  /// 显示新设备自报的名称，等用户点「授权」。
  confirm,

  /// 正在加密和发送。
  sending,

  /// 已发出，等新设备收到。
  waiting,

  /// 显示短码，等新设备完成。
  showingCode,

  /// 收到正确的完成确认。
  done,

  /// 已发出，但没有收到完成确认。
  unconfirmed,

  /// 没有发出，[PairingSender.errorKey] 是原因。
  failed,
}

/// 旧设备一侧的扫码授权（规格 6.5 的 O）。离开页面时清掉密钥。
class PairingSender extends ChangeNotifier {
  PairingSender({
    PairingApi api = const PairingApi(),
    PairingLocal local = const PairingLocal(),
    DateTime Function() now = DateTime.now,
    Duration pollInterval = const Duration(seconds: 2),
  })  : _api = api,
        _local = local,
        _now = now,
        _pollInterval = pollInterval;

  static const Duration _scanTtl = Duration(seconds: 120);

  /// 发出后服务器保留 120 秒，多等一会儿再放弃，由服务器判断过期。
  static const Duration _resultTtl = Duration(seconds: 130);

  final PairingApi _api;
  final PairingLocal _local;
  final DateTime Function() _now;
  final Duration _pollInterval;
  final _logger = createLogger();

  PairingSenderStage _stage = PairingSenderStage.scanning;
  PairingSenderStage get stage => _stage;

  String? _errorKey;
  String? get errorKey => _errorKey;

  /// 新设备自报的名称和类型，已去掉控制字符，可能为空。
  String _peerName = '';
  String get peerName => _peerName;
  String _peerType = '';
  String get peerType => _peerType;

  /// 要在新设备上输入的 6 位数，只在 [PairingSenderStage.showingCode] 时有。
  String? _shortCode;
  String? get shortCode => _shortCode;

  bool get canAuthorize => _local.canAuthorize;

  PairingRun? _run;
  PairingQr? _qr;
  PairingKeys? _keys;
  String? _rejected;

  /// 密文可能已经到了服务器。第一次发出之前就记下：答复丢了也算。
  bool _sent = false;
  bool _disposed = false;

  /// 回到扫码。
  void restart() {
    if (_disposed) return;
    _reset();
    _rejected = null;
    _setStage(PairingSenderStage.scanning);
  }

  /// 摄像头扫到的内容。摄像头会连续上报同一个码，不合格的只提示一次。
  Future<void> onScanned(String content) async {
    if (content == _rejected) return;
    await submitQr(content);
  }

  /// 核对二维码并查新设备的信息。调试版的粘贴也走这里。
  Future<void> submitQr(String content) async {
    if (_disposed || _stage != PairingSenderStage.scanning) return;
    final userId = _local.userId;
    if (userId == null || !_local.canAuthorize) {
      return _fail('md_auth_gate_blocked');
    }
    final PairingQr qr;
    try {
      qr = PairingQr.decode(content);
    } on E2eeException {
      return _reject(content, 'md_auth_scan_invalid');
    }
    if (qr.userId != userId) {
      return _reject(content, 'md_auth_scan_other_account');
    }
    _qr = qr;
    final run = _run = PairingRun(
        userId: userId,
        currentUserId: () => _local.userId,
        now: _now,
        pollInterval: _pollInterval);
    _setStage(PairingSenderStage.checking);
    await _guarded(run, () async {
      final peer = await run.guard(_api.getPeer(qr.pairingId));
      if (peer['status'] != 'waiting') {
        throw const PairingApiException(PairingApiException.codeStateInvalid);
      }
      _peerName = cleanDeviceName(peer['device_name']);
      _peerType = deviceTypeLabel(peer['device_type']);
      _setStage(PairingSenderStage.confirm);
    });
  }

  /// 用户确认授权：加密、发送，然后等新设备。
  Future<void> authorize() async {
    final run = _run;
    final qr = _qr;
    if (_stage != PairingSenderStage.confirm || run == null || qr == null) {
      return;
    }
    // 停在确认页期间，这个账号可能已在别处重置身份
    if (!_local.canAuthorize) {
      _reset();
      return _fail('md_auth_gate_blocked');
    }
    _setStage(PairingSenderStage.sending);
    await _guarded(run, () async {
      final ciphertext = await _send(run, qr);
      _setStage(PairingSenderStage.waiting);
      await _awaitResult(run, qr.pairingId, ciphertext);
    });
  }

  /// 执行一段流程。发出之前出错算失败；发出之后只能说「未能确认」。
  Future<void> _guarded(PairingRun run, Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      if (!identical(_run, run) || _disposed) return;
      _logger.w('授权新设备中止: ${e is PairingApiException ? e : e.runtimeType}');
      if (_sent) {
        final id = _qr!.pairingId;
        // 换了账号就不能通知：那会用新账号的 token 发请求
        if (run.active) unawaited(_cancelQuietly(id));
        _reset();
        return _setStage(PairingSenderStage.unconfirmed);
      }
      _reset();
      _fail(switch (e) {
        PairingApiException(
          code: PairingApiException.codeNotFound ||
              PairingApiException.codeStateInvalid
        ) =>
          'md_auth_not_found',
        _ => 'md_auth_failed',
      });
    }
  }

  Future<void> _cancelQuietly(String id) async {
    try {
      await _api.cancel(id);
    } catch (_) {
      // 服务器上到期会自己删
    }
  }

  Future<Uint8List> _send(PairingRun run, PairingQr qr) async {
    final deadline = _now().add(_scanTtl);
    final ephemeral = randomBytes(32);
    PairingPayload? payload;
    try {
      payload = await _local.exportPayload();
      run.check();
      final publicKey = await run.guard(x25519PublicKey(ephemeral));
      final keys = await PairingKeys.derive(
        privateKey: ephemeral,
        remotePublicKey: qr.ephemeralPublicKey,
        secret: qr.secret,
        transcript: pairingTranscript(
          userId: run.userId,
          pairingId: qr.pairingId,
          newDevicePublicKey: qr.ephemeralPublicKey,
          oldDevicePublicKey: publicKey,
          identityFingerprint: payload.fingerprint,
        ),
      );
      if (!run.active) keys.wipe();
      run.check();
      _keys = keys;
      final plaintext = payload.encode();
      final Uint8List ciphertext;
      try {
        ciphertext = await run.guard(keys.seal(plaintext));
      } finally {
        plaintext.fillRange(0, plaintext.length, 0);
      }
      if (ciphertext.length > kPairingMaxCiphertext) {
        throw const E2eeInvalidInputException('载荷超过上限');
      }
      var attempts = 0;
      _sent = true;
      try {
        await run.retry(deadline, () {
          attempts++;
          return _api.submitPayload(qr.pairingId, publicKey, ciphertext);
        });
      } on PairingApiException catch (e) {
        // 上一次其实已经成功，只是没收到答复。要是别人的密文抢先了，
        // 新设备解不开或短码对不上
        if (e.code != PairingApiException.codeStateInvalid || attempts < 2) {
          rethrow;
        }
      }
      return ciphertext;
    } finally {
      ephemeral.fillRange(0, ephemeral.length, 0);
      payload?.wipe();
    }
  }

  /// 拿到随机数就显示短码，拿到正确的确认值才算完成。
  Future<void> _awaitResult(
      PairingRun run, String id, Uint8List ciphertext) async {
    final deadline = _now().add(_resultTtl);
    final expected = _keys!.confirmation();
    while (true) {
      // 先查再看时间：App 刚从后台回来时，结果可能已经在服务器上了
      try {
        final peer = await run.guard(_api.getPeer(id));
        final confirm = _decode(peer['confirm'], expected.length);
        if (confirm != null) {
          if (!constantTimeEquals(confirm, expected)) {
            throw const E2eeAuthenticationException();
          }
          _reset();
          return _setStage(PairingSenderStage.done);
        }
        // 只认第一次拿到的随机数
        if (_shortCode == null) {
          final nonce = _decode(peer['nonce'], kPairingNonceLength);
          if (nonce != null) {
            _shortCode = _keys!.shortCode(ciphertext, nonce);
            _setStage(PairingSenderStage.showingCode);
          }
        }
      } on PairingNetworkException {
        // 网络抖动，继续等
      }
      if (!_now().isBefore(deadline)) {
        throw const PairingApiException(PairingApiException.codeNotFound);
      }
      await run.wait(_pollInterval);
    }
  }

  /// 还没有时是空串，返回 null；格式不对抛 [E2eeException]。
  static Uint8List? _decode(Object? value, int length) {
    if (value is! String || value.isEmpty) return null;
    final bytes = strictBase64Decode(value, '配对数据');
    requireLength(bytes, length, '配对数据');
    return bytes;
  }

  void _reject(String content, String key) {
    _rejected = content;
    _errorKey = key;
    _setStage(PairingSenderStage.scanning);
  }

  void _fail(String key) {
    _errorKey = key;
    _setStage(PairingSenderStage.failed);
  }

  void _reset() {
    _run?.stop();
    _run = null;
    _sent = false;
    _qr?.secret.fillRange(0, 32, 0);
    _qr = null;
    _keys?.wipe();
    _keys = null;
    _shortCode = null;
    _errorKey = null;
  }

  void _setStage(PairingSenderStage stage) {
    _stage = stage;
    if (stage != PairingSenderStage.failed &&
        stage != PairingSenderStage.scanning) {
      _errorKey = null;
    }
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _reset();
    super.dispose();
  }
}
