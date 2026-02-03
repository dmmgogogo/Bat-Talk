import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../config/app_config.dart';
import 'key_service.dart';
import 'session_service.dart';

/// Signal Protocol 加密服务
/// 注意：这是一个简化版本，实际应该使用 libsignal_protocol_dart 库
class SignalProtocolService {
  final KeyService _keyService = KeyService();
  final SessionService _sessionService = SessionService();
  final Logger _logger = Logger();

  static final SignalProtocolService _instance =
      SignalProtocolService._internal();
  factory SignalProtocolService() => _instance;
  SignalProtocolService._internal();

  /// 初始化密钥（首次使用）
  Future<void> initializeKeys({required String deviceId}) async {
    try {
      // 检查本地是否已有密钥
      final localKeys = await _keyService.getLocalKeys();
      if (localKeys != null) {
        _logger.i('密钥已存在，跳过初始化');
        return;
      }

      // 生成身份密钥对（Identity Key Pair）
      final identityKeyPair = _generateKeyPair();
      final registrationId = _generateRegistrationId();

      // 保存到本地
      await _keyService.saveKeysLocally(
        identityKeyPair: base64Encode(utf8.encode(jsonEncode(identityKeyPair))),
        registrationId: registrationId,
        deviceId: deviceId,
      );

      // 上传身份密钥到服务器
      await _keyService.uploadIdentityKey(
        deviceId: deviceId,
        registrationId: registrationId,
        identityKey:
            base64Encode(utf8.encode(identityKeyPair['publicKey'] ?? '')),
      );

      // 生成并上传 PreKeys
      await _generateAndUploadPreKeys(deviceId);

      // 生成并上传签名 PreKey
      await _generateAndUploadSignedPreKey(deviceId);

      _logger.i('密钥初始化完成');
    } catch (e) {
      _logger.e('密钥初始化失败', error: e);
      rethrow;
    }
  }

  /// 生成并上传 PreKeys
  Future<void> _generateAndUploadPreKeys(String deviceId) async {
    final preKeys = <Map<String, dynamic>>[];
    for (int i = 1; i <= AppConfig.preKeyCount; i++) {
      final keyPair = _generateKeyPair();
      preKeys.add({
        'prekey_id': i,
        'public_key': base64Encode(utf8.encode(keyPair['publicKey'] ?? '')),
      });
    }

    await _keyService.uploadPreKeys(
      deviceId: deviceId,
      preKeys: preKeys,
    );
  }

  /// 生成并上传签名 PreKey
  Future<void> _generateAndUploadSignedPreKey(String deviceId) async {
    final signedPreKeyPair = _generateKeyPair();
    final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    // 简化：使用 publicKey 的 hash 作为签名
    final signature = _sign(signedPreKeyPair['publicKey'] ?? '');

    await _keyService.uploadSignedPreKey(
      deviceId: deviceId,
      signedPreKey: {
        'signed_prekey_id': 1,
        'public_key':
            base64Encode(utf8.encode(signedPreKeyPair['publicKey'] ?? '')),
        'signature': base64Encode(utf8.encode(signature)),
        'timestamp': timestamp,
      },
    );
  }

  /// 加密消息
  Future<String> encryptMessage({
    required String plaintext,
    required int recipientUserId,
    String? recipientDeviceId,
  }) async {
    try {
      // 获取或创建与对方的 Session
      final session = await _getOrCreateSession(
        recipientUserId,
        recipientDeviceId ?? AppConfig.defaultDeviceId,
      );

      // 简化版加密：使用 AES-like 加密（实际应使用 Signal Protocol 的 Double Ratchet）
      final encrypted = _simpleEncrypt(plaintext, session['sessionKey']);

      return base64Encode(utf8.encode(encrypted));
    } catch (e) {
      _logger.e('加密消息失败', error: e);
      rethrow;
    }
  }

  /// 解密消息
  Future<String> decryptMessage({
    required String encryptedContent,
    required int senderUserId,
    String? senderDeviceId,
  }) async {
    try {
      // 获取 Session
      final session = await _getSession(
        senderUserId,
        senderDeviceId ?? AppConfig.defaultDeviceId,
      );

      if (session == null) {
        throw Exception('Session 不存在');
      }

      // 简化版解密
      final encrypted = utf8.decode(base64Decode(encryptedContent));
      final plaintext = _simpleDecrypt(encrypted, session['sessionKey']);

      return plaintext;
    } catch (e) {
      _logger.e('解密消息失败', error: e);
      rethrow;
    }
  }

  /// 获取或创建 Session
  Future<Map<String, dynamic>> _getOrCreateSession(
    int contactUserId,
    String contactDeviceId,
  ) async {
    // 先从本地查找
    final localSession = await _getLocalSession(contactUserId, contactDeviceId);
    if (localSession != null) {
      return localSession;
    }

    // 从服务器查找
    final remoteSession = await _sessionService.getSession(
      contactUserId: contactUserId,
      contactDeviceId: contactDeviceId,
    );

    if (remoteSession != null) {
      // 保存到本地
      await _saveLocalSession(contactUserId, contactDeviceId, {
        'sessionKey':
            'mock_session_key_${DateTime.now().millisecondsSinceEpoch}',
        'sessionId': remoteSession['session_id'],
      });
      return remoteSession;
    }

    // 不存在，执行 X3DH 密钥协商
    return await _performX3DHKeyAgreement(contactUserId, contactDeviceId);
  }

  /// 执行 X3DH 密钥协商
  Future<Map<String, dynamic>> _performX3DHKeyAgreement(
    int contactUserId,
    String contactDeviceId,
  ) async {
    // 获取对方的 PreKey Bundle
    final preKeyBundle = await _keyService.getPreKeyBundle(
      contactUserId,
      deviceId: contactDeviceId,
    );

    // 简化版：直接生成 session key
    final sessionKey =
        'mock_session_key_${DateTime.now().millisecondsSinceEpoch}';

    // 创建 Session（上传到服务器）
    final result = await _sessionService.createSession(
      contactUserId: contactUserId,
      contactDeviceId: contactDeviceId,
      sessionData: base64Encode(utf8.encode(jsonEncode({
        'sessionKey': sessionKey,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      }))),
    );

    // 保存到本地
    final session = {
      'sessionKey': sessionKey,
      'sessionId': result['session_id'],
      'conversationId': result['conversation_id'],
    };

    await _saveLocalSession(contactUserId, contactDeviceId, session);

    return session;
  }

  /// 获取 Session
  Future<Map<String, dynamic>?> _getSession(
    int contactUserId,
    String contactDeviceId,
  ) async {
    return await _getLocalSession(contactUserId, contactDeviceId);
  }

  /// 从本地获取 Session
  Future<Map<String, dynamic>?> _getLocalSession(
    int contactUserId,
    String contactDeviceId,
  ) async {
    final box = await Hive.openBox(AppConfig.sessionsBox);
    final key = '${contactUserId}_$contactDeviceId';
    final sessionData = box.get(key);

    if (sessionData == null) {
      return null;
    }

    return jsonDecode(sessionData);
  }

  /// 保存 Session 到本地
  Future<void> _saveLocalSession(
    int contactUserId,
    String contactDeviceId,
    Map<String, dynamic> session,
  ) async {
    final box = await Hive.openBox(AppConfig.sessionsBox);
    final key = '${contactUserId}_$contactDeviceId';
    await box.put(key, jsonEncode(session));
  }

  // ============= 工具方法 =============

  /// 生成密钥对（简化版）
  Map<String, String> _generateKeyPair() {
    final random = Random.secure();
    final privateKey = List.generate(32, (_) => random.nextInt(256)).join(',');
    final publicKey =
        'pub_${sha256.convert(utf8.encode(privateKey)).toString().substring(0, 32)}';

    return {
      'privateKey': privateKey,
      'publicKey': publicKey,
    };
  }

  /// 生成注册 ID
  int _generateRegistrationId() {
    return Random.secure().nextInt(16383) + 1;
  }

  /// 签名（简化版）
  String _sign(String data) {
    return sha256.convert(utf8.encode(data)).toString();
  }

  /// 简化版加密
  String _simpleEncrypt(String plaintext, String key) {
    // 实际应使用 AES-256-CBC
    final keyHash = sha256.convert(utf8.encode(key)).toString();
    return 'encrypted_${keyHash.substring(0, 8)}_$plaintext';
  }

  /// 简化版解密
  String _simpleDecrypt(String ciphertext, String key) {
    // 实际应使用 AES-256-CBC
    final keyHash = sha256.convert(utf8.encode(key)).toString();
    final prefix = 'encrypted_${keyHash.substring(0, 8)}_';
    if (ciphertext.startsWith(prefix)) {
      return ciphertext.substring(prefix.length);
    }
    throw Exception('解密失败');
  }
}
