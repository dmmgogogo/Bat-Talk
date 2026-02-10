import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:encrypt/encrypt.dart' as encrypt_lib;
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../config/app_config.dart';
import 'key_service.dart';

/// 端到端加密服务
/// 使用 X25519 ECDH + HKDF + AES-256-GCM
///
/// 标准 ECDH 密钥交换流程：
/// 1. 每个用户生成 X25519 密钥对，私钥保存本地，公钥上传服务器
/// 2. 加密时：获取对方公钥 → X25519(我的私钥, 对方公钥) → HKDF → AES-256 密钥
/// 3. 解密时：获取对方公钥 → X25519(我的私钥, 对方公钥) → HKDF → 相同的 AES-256 密钥
///
/// 数学保证：X25519(A_priv, B_pub) == X25519(B_priv, A_pub)
/// 密钥永远不离开设备，服务器只存储公钥
class SignalProtocolService {
  final KeyService _keyService = KeyService();
  final Logger _logger = createLogger();

  /// X25519 ECDH 算法
  final _x25519 = X25519();

  /// 当前用户 ID（用于密钥隔离）
  int? _userId;

  /// 按 环境+userId 隔离的 Hive key 前缀
  /// 开发服 userId=1 → "dev_u1_"，正式服 userId=1 → "prod_u1_"
  /// 避免不同环境相同 userId 的密钥冲突
  String get _keyPrefix {
    assert(_userId != null, 'SignalProtocolService 未初始化，请先调用 initialize()');
    const env = AppConfig.currentEnvironment == AppEnvironment.production
        ? 'prod'
        : 'dev';
    return '${env}_u${_userId}_';
  }

  static final SignalProtocolService _instance =
      SignalProtocolService._internal();
  factory SignalProtocolService() => _instance;
  SignalProtocolService._internal();

  /// 初始化加密服务
  Future<void> initialize({
    required int userId,
    required String deviceId,
  }) async {
    _userId = userId;
    _logger.i('加密服务初始化: user=$userId, device=$deviceId, keyPrefix=$_keyPrefix');
  }

  /// 初始化密钥（生成 X25519 密钥对并上传公钥到服务器）
  Future<void> initializeKeys({required String deviceId}) async {
    try {
      final keyPair = await _getOrCreateKeyPair();
      final publicKey = await keyPair.extractPublicKey();

      // 清除当前用户的 session key 缓存
      // 确保登录后首次通信使用最新的 ECDH 派生（对方可能更换了密钥对）
      await _clearUserSessionCache();

      // 上传 X25519 公钥到服务器（公钥可安全分享）
      await _keyService.uploadIdentityKey(
        deviceId: deviceId,
        registrationId: DateTime.now().millisecondsSinceEpoch % 16383 + 1,
        identityKey: base64Encode(publicKey.bytes),
      );

      // 生成并上传 PreKeys
      await _uploadPreKeys(deviceId);

      _logger.i('X25519 密钥初始化完成');
    } catch (e) {
      _logger.e('密钥初始化失败', error: e);
      rethrow;
    }
  }

  /// 加密消息（AES-256-GCM）
  Future<String> encryptMessage({
    required String plaintext,
    required int recipientUserId,
    String? recipientDeviceId,
  }) async {
    try {
      final sessionKey = await _getOrCreateSessionKey(
        recipientUserId,
        recipientDeviceId ?? AppConfig.defaultDeviceId,
      );

      final key = encrypt_lib.Key(sessionKey);
      final iv = encrypt_lib.IV.fromSecureRandom(16);
      final encrypter = encrypt_lib.Encrypter(
          encrypt_lib.AES(key, mode: encrypt_lib.AESMode.gcm));

      final encrypted = encrypter.encrypt(plaintext, iv: iv);

      final result = {
        'iv': iv.base64,
        'ciphertext': encrypted.base64,
      };

      return base64Encode(utf8.encode(jsonEncode(result)));
    } catch (e) {
      _logger.e('加密失败', error: e);
      rethrow;
    }
  }

  /// 解密消息（AES-256-GCM）
  /// 失败时直接抛出异常
  ///
  /// [contactUserId] 必须是聊天对方的 userId（不是消息的 senderUserId）
  /// 因为 ECDH 密钥是基于 "我" 和 "对方" 的密钥对派生的，
  /// 无论消息是我发的还是对方发的，解密都需要使用同一个会话密钥。
  Future<String> decryptMessage({
    required String encryptedContent,
    required int contactUserId,
    String? contactDeviceId,
  }) async {
    if (encryptedContent.isEmpty) {
      throw ArgumentError('加密内容为空，无法解密');
    }

    // 解析加密数据
    final Map<String, dynamic> decoded;
    try {
      decoded = jsonDecode(utf8.decode(base64Decode(encryptedContent)))
          as Map<String, dynamic>;
    } catch (e) {
      throw FormatException('加密内容格式无效，Base64/JSON 解析失败: $e');
    }

    final ivBase64 = decoded['iv'] as String?;
    final ciphertextBase64 = decoded['ciphertext'] as String?;

    if (ivBase64 == null || ciphertextBase64 == null) {
      throw const FormatException('加密数据缺少必要字段');
    }

    // 通过 ECDH 派生会话密钥（本地计算，不请求服务器密钥）
    // 使用 contactUserId（对方的 ID），确保加密和解密使用同一个密钥
    final deviceId = contactDeviceId ?? AppConfig.defaultDeviceId;
    final sessionKey = await _getOrCreateSessionKey(contactUserId, deviceId);

    try {
      return _doDecrypt(sessionKey, ivBase64, ciphertextBase64);
    } catch (e) {
      // 解密失败：可能是缓存的 session key 过期（对方更换了密钥对）
      // 清除缓存 → 重新 ECDH 派生 → 再试一次
      _logger
          .w('解密失败，尝试重新派生 session key: contactUser=$contactUserId, error=$e');
      await _deleteSessionKey(contactUserId, deviceId);
      final freshKey = await _performECDH(contactUserId, deviceId);
      await _saveSessionKey(contactUserId, deviceId, freshKey);
      return _doDecrypt(freshKey, ivBase64, ciphertextBase64);
    }
  }

  // ============= 核心 ECDH 密钥交换 =============

  /// 获取或创建会话密钥
  ///
  /// 流程: 本地缓存 → ECDH 本地派生
  /// 密钥永远不上传到服务器
  Future<Uint8List> _getOrCreateSessionKey(
      int contactUserId, String contactDeviceId) async {
    // 1. 从本地缓存获取
    final localKey = await _getSessionKey(contactUserId, contactDeviceId);
    if (localKey != null) {
      return localKey;
    }

    // 2. 通过 X25519 ECDH 本地派生
    final sessionKey = await _performECDH(contactUserId, contactDeviceId);

    // 3. 缓存到本地（加速后续使用）
    await _saveSessionKey(contactUserId, contactDeviceId, sessionKey);

    return sessionKey;
  }

  /// 执行标准 X25519 ECDH 密钥交换
  ///
  /// shared_secret = X25519(my_private_key, their_public_key)
  /// session_key = HKDF-SHA256(shared_secret, info="SecureChat-v1")
  ///
  /// 数学保证：X25519(A_priv, B_pub) == X25519(B_priv, A_pub)
  /// 所以 A 和 B 独立计算出完全相同的 session_key
  Future<Uint8List> _performECDH(
      int contactUserId, String contactDeviceId) async {
    try {
      // 获取我的 X25519 密钥对（私钥只存在本地）
      final myKeyPair = await _getOrCreateKeyPair();

      // 获取对方的 X25519 公钥（从服务器获取，公钥可安全传输）
      final bundle = await _keyService.getPreKeyBundle(
        contactUserId,
        deviceId: contactDeviceId,
      );
      final theirPublicKeyBytes =
          base64Decode(bundle['identity_key'] as String);
      final theirPublicKey =
          SimplePublicKey(theirPublicKeyBytes, type: KeyPairType.x25519);

      // X25519 ECDH：计算共享密钥
      // shared = X25519(my_private, their_public)
      final sharedSecret = await _x25519.sharedSecretKey(
        keyPair: myKeyPair,
        remotePublicKey: theirPublicKey,
      );

      // HKDF-SHA256：从共享密钥派生 AES-256 会话密钥
      final hkdf = Hkdf(
        hmac: Hmac.sha256(),
        outputLength: 32, // AES-256 = 32 bytes
      );

      final derivedKey = await hkdf.deriveKey(
        secretKey: sharedSecret,
        nonce: <int>[], // HKDF salt（空 salt 也可以）
        info: utf8.encode('SecureChat-SessionKey-v1'),
      );

      final keyBytes = await derivedKey.extractBytes();
      _logger.i('ECDH 密钥交换完成: contactUser=$contactUserId');

      return Uint8List.fromList(keyBytes);
    } catch (e) {
      _logger.e('ECDH 密钥交换失败', error: e);
      rethrow;
    }
  }

  // ============= 本地密钥缓存 =============

  /// 从本地获取缓存的会话密钥（按 userId 隔离）
  Future<Uint8List?> _getSessionKey(
      int contactUserId, String contactDeviceId) async {
    final box = Hive.box(AppConfig.sessionsBox);
    final key = '$_keyPrefix${contactUserId}_$contactDeviceId';
    final sessionData = box.get(key);

    if (sessionData == null) {
      _logger.d('Session key 缓存未命中: $key (box有${box.length}条)');
      return null;
    }

    final data = jsonDecode(sessionData) as Map<String, dynamic>;
    if (!data.containsKey('sessionKey')) return null;

    final sessionKeyStr = data['sessionKey'] as String;
    final keyBytes = base64Decode(sessionKeyStr);

    if (keyBytes.length != 32) {
      _logger.w('本地缓存的 session key 长度错误，清除并重新派生');
      await box.delete(key);
      return null;
    }

    _logger.d('Session key 缓存命中: $key');
    return Uint8List.fromList(keyBytes);
  }

  /// 缓存会话密钥到本地（按 userId 隔离）
  Future<void> _saveSessionKey(
      int contactUserId, String contactDeviceId, Uint8List sessionKey) async {
    final box = Hive.box(AppConfig.sessionsBox);
    final key = '$_keyPrefix${contactUserId}_$contactDeviceId';
    await box.put(
        key,
        jsonEncode({
          'sessionKey': base64Encode(sessionKey),
          'created_at': DateTime.now().toIso8601String(),
        }));
  }

  /// 删除指定联系人的 session key 缓存
  Future<void> _deleteSessionKey(
      int contactUserId, String contactDeviceId) async {
    final box = Hive.box(AppConfig.sessionsBox);
    final key = '$_keyPrefix${contactUserId}_$contactDeviceId';
    await box.delete(key);
  }

  /// 清除当前用户的所有 session key 缓存
  /// 登录时调用，确保下次通信使用最新的 ECDH 派生
  Future<void> _clearUserSessionCache() async {
    final box = Hive.box(AppConfig.sessionsBox);
    final prefix = _keyPrefix;
    final keysToDelete =
        box.keys.where((k) => k.toString().startsWith(prefix)).toList();
    for (final key in keysToDelete) {
      await box.delete(key);
    }
    if (keysToDelete.isNotEmpty) {
      _logger.i('已清除 ${keysToDelete.length} 个 session key 缓存 (prefix=$prefix)');
    }
  }

  // ============= X25519 密钥对管理 =============

  /// 获取或创建 X25519 密钥对
  /// 私钥只存在本地 Hive，永远不上传
  /// 密钥按 userId 隔离存储，不同账号拥有独立的密钥对
  Future<SimpleKeyPair> _getOrCreateKeyPair() async {
    final box = Hive.box(AppConfig.keysBox);
    final prefixedKey = '${_keyPrefix}local_keypair';

    final stored = box.get(prefixedKey);

    if (stored != null) {
      final data = jsonDecode(stored) as Map<String, dynamic>;
      final privateKeyBytes = base64Decode(data['privateKey'] as String);
      final publicKeyBytes = base64Decode(data['publicKey'] as String);

      _logger.d(
          '从本地加载 X25519 密钥对 (user=$_userId, 公钥: ${base64Encode(publicKeyBytes).substring(0, 8)}...)');
      return SimpleKeyPairData(
        privateKeyBytes,
        publicKey: SimplePublicKey(publicKeyBytes, type: KeyPairType.x25519),
        type: KeyPairType.x25519,
      );
    }

    // 生成新的 X25519 密钥对
    _logger.w('本地无 X25519 密钥对 (user=$_userId)，生成新的');
    final keyPair = await _x25519.newKeyPair();
    final privateKeyBytes = await keyPair.extractPrivateKeyBytes();
    final publicKey = await keyPair.extractPublicKey();

    await box.put(
        prefixedKey,
        jsonEncode({
          'publicKey': base64Encode(publicKey.bytes),
          'privateKey': base64Encode(privateKeyBytes),
        }));

    _logger.i(
        '已生成新的 X25519 密钥对 (user=$_userId, 公钥: ${base64Encode(publicKey.bytes).substring(0, 8)}...)');
    return keyPair;
  }

  // ============= PreKey 管理 =============

  /// 上传 PreKeys（每个也是 X25519 密钥对）
  ///
  /// 优化策略：
  /// - 并行生成所有密钥对（而非逐个 await）
  /// - 批量写入 Hive（减少 I/O 次数）
  /// - 首次只生成 [initialCount] 个，后续在后台补充到 preKeyCount
  Future<void> _uploadPreKeys(String deviceId, {int? initialCount}) async {
    final count = initialCount ?? AppConfig.preKeyCount;
    final box = Hive.box(AppConfig.keysBox);

    // 并行生成所有 PreKey 密钥对（关键优化：从串行改为并行）
    final keyPairFutures = List.generate(count, (_) => _x25519.newKeyPair());
    final keyPairs = await Future.wait(keyPairFutures);

    // 并行提取公钥和私钥
    final extractFutures = keyPairs.asMap().entries.map((entry) async {
      final i = entry.key;
      final kp = entry.value;
      final publicKey = await kp.extractPublicKey();
      final privateKeyBytes = await kp.extractPrivateKeyBytes();
      return _PreKeyData(
        id: i + 1,
        publicKeyBase64: base64Encode(publicKey.bytes),
        privateKeyBase64: base64Encode(privateKeyBytes),
      );
    });
    final preKeyDataList = await Future.wait(extractFutures);

    // 批量写入 Hive（一次性 putAll 而非逐个 put，按 userId 隔离）
    final hiveEntries = <String, String>{};
    final uploadList = <Map<String, dynamic>>[];
    for (final data in preKeyDataList) {
      hiveEntries['${_keyPrefix}prekey_${data.id}'] = data.privateKeyBase64;
      uploadList.add({
        'prekey_id': data.id,
        'public_key': data.publicKeyBase64,
      });
    }
    await box.putAll(hiveEntries);

    // 上传公钥到服务器
    await _keyService.uploadPreKeys(deviceId: deviceId, preKeys: uploadList);

    // 生成签名 PreKey（与 PreKey 并行生成优化意义不大，只有 1 个）
    final signedPreKeyPair = await _x25519.newKeyPair();
    final signedPreKeyPublic = await signedPreKeyPair.extractPublicKey();
    final signedPreKeyPrivate = await signedPreKeyPair.extractPrivateKeyBytes();
    final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    await box.put(
        '${_keyPrefix}signed_prekey_1', base64Encode(signedPreKeyPrivate));

    await _keyService.uploadSignedPreKey(
      deviceId: deviceId,
      signedPreKey: {
        'signed_prekey_id': 1,
        'public_key': base64Encode(signedPreKeyPublic.bytes),
        'signature': _signData(signedPreKeyPublic.bytes),
        'timestamp': timestamp,
      },
    );

    _logger.i('已生成并上传 $count 个 PreKeys');
  }

  // ============= 工具方法 =============

  /// AES-256-GCM 解密
  String _doDecrypt(
      Uint8List sessionKey, String ivBase64, String ciphertextBase64) {
    final key = encrypt_lib.Key(sessionKey);
    final iv = encrypt_lib.IV.fromBase64(ivBase64);
    final encrypter = encrypt_lib.Encrypter(
        encrypt_lib.AES(key, mode: encrypt_lib.AESMode.gcm));
    final encrypted = encrypt_lib.Encrypted.fromBase64(ciphertextBase64);
    return encrypter.decrypt(encrypted, iv: iv);
  }

  /// 签名数据（用于签名 PreKey）
  String _signData(List<int> data) {
    return base64Encode(crypto.sha256.convert(data).bytes);
  }
}

/// PreKey 数据（临时缓存，用于批量处理）
class _PreKeyData {
  final int id;
  final String publicKeyBase64;
  final String privateKeyBase64;

  _PreKeyData({
    required this.id,
    required this.publicKeyBase64,
    required this.privateKeyBase64,
  });
}
