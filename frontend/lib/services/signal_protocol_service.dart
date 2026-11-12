import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:encrypt/encrypt.dart' as encrypt_lib;
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../utils/sas_emoji.dart';
import '../config/app_config.dart';
import 'key_service.dart';

/// 在后台 Isolate 中生成 PreKey 密钥对（CPU 密集型，避免阻塞 UI 线程导致 ANR）
Future<List<Map<String, String>>> _generatePreKeyPairsInBackground(
    int count) async {
  final x25519 = X25519();
  final totalCount = count + 1; // +1 for signed PreKey
  final futures = List.generate(totalCount, (_) => x25519.newKeyPair());
  final keyPairs = await Future.wait(futures);

  final results = <Map<String, String>>[];
  for (final kp in keyPairs) {
    final pub = await kp.extractPublicKey();
    final priv = await kp.extractPrivateKeyBytes();
    results.add({
      'pub': base64Encode(pub.bytes),
      'priv': base64Encode(priv),
    });
  }
  return results;
}

/// 本机没有当前账号的身份密钥对（X25519）。
///
/// 加解密和 ECDH 路径只读本机已有的密钥，读不到就抛这个异常，绝不当场生成：
/// 换新手机登录后如果在解密时悄悄生成一把新钥，之后就没法再从旧手机迁移密钥了。
/// 新密钥只在 [SignalProtocolService.initializeKeys] 里生成。
class NoIdentityKeyException implements Exception {
  final int? userId;

  const NoIdentityKeyException({this.userId});

  @override
  // 发送失败提示条会直接拼接 toString()，这里不带 userId，用中性短句
  String toString() => 'No identity key on this device';
}

/// 服务器给我的群密钥包裹，用本机身份钥解不开（会话密钥已拿到，解密失败）。
class GroupKeyUnwrapFailedException implements Exception {
  const GroupKeyUnwrapFailedException();

  @override
  String toString() => 'Group key wrapped for a different identity key';
}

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

  /// 内存缓存的密钥对，避免每次解密都从 Hive 读取
  SimpleKeyPair? _cachedKeyPair;

  /// 身份密钥写入锁的队尾：initializeKeys 的「查无钥→生成→写盘」和
  /// 换机迁移的导入写入都排在这条链上，互不交错。
  Future<void> _keyWriteTail = Future.value();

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
    _cachedKeyPair = null;
    _logger.i('加密服务初始化: user=$userId, device=$deviceId, keyPrefix=$_keyPrefix');
  }

  /// 上传本机身份公钥和 PreKeys 到服务器。
  ///
  /// 默认只上传已有的钥：本机无钥时抛 [NoIdentityKeyException]，不生成。
  /// [allowGenerate] 为 true 时本机无钥会生成新钥——只有登录闸门
  /// （IdentityKeyGate，ADR 0002）可以这样调用；别处无条件生成会让换机用户
  /// 在迁移前就把服务器公钥换掉。
  ///
  /// 新生成的钥和「上传未完成」标记一起落盘，上传成功后才清标记；
  /// 上传失败照常抛错，本机钥保留，冷启动见到标记会重传。
  Future<void> initializeKeys({
    required String deviceId,
    bool allowGenerate = false,
  }) async {
    // 上传期间可能切了账号：标记键在入口按当前账号取定
    final uploadPendingKey = '$_keyPrefix$_uploadPendingSuffix';
    try {
      // 加解密路径一律用 loadKeyPair()，无钥时抛异常
      // 「查无钥→生成→写盘」在写入锁内完成，与迁移导入互斥；锁内再查一次本机
      final keyPair = await runWithKeyWriteLock(() async {
        try {
          return await loadKeyPair();
        } on NoIdentityKeyException {
          if (!allowGenerate) rethrow;
          return _createAndSaveKeyPair();
        }
      });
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

      await Hive.box(AppConfig.keysBox).delete(uploadPendingKey);
      _logger.i('X25519 密钥初始化完成');
    } catch (e) {
      _logger.e('密钥初始化失败', error: e);
      rethrow;
    }
  }

  /// 加密消息（AES-256-GCM + 密钥指纹）
  ///
  /// v2 格式在密文中嵌入双方密钥指纹 (sfp/rfp)，
  /// 解密时可据此查找历史密钥，解决对方换密钥后旧消息无法解密的问题。
  Future<String> encryptMessage({
    required String plaintext,
    required int recipientUserId,
    String? recipientDeviceId,
  }) async {
    try {
      final deviceId = recipientDeviceId ?? AppConfig.defaultDeviceId;
      final ecdhResult = await _performECDHWithFingerprints(
        recipientUserId, deviceId,
      );

      final key = encrypt_lib.Key(ecdhResult.sessionKey);
      final iv = encrypt_lib.IV.fromSecureRandom(16);
      final encrypter = encrypt_lib.Encrypter(
          encrypt_lib.AES(key, mode: encrypt_lib.AESMode.gcm));

      final encrypted = encrypter.encrypt(plaintext, iv: iv);

      final result = {
        'v': 2,
        'iv': iv.base64,
        'ciphertext': encrypted.base64,
        'sfp': ecdhResult.myFingerprint,
        'rfp': ecdhResult.theirFingerprint,
      };

      return base64Encode(utf8.encode(jsonEncode(result)));
    } catch (e) {
      _logger.e('加密失败', error: e);
      rethrow;
    }
  }

  /// 解密消息（AES-256-GCM）
  ///
  /// 支持两种格式：
  /// - v2（有 sfp/rfp）: 根据密钥指纹查找正确的公钥，精确解密
  /// - v1（无指纹）: 向后兼容，使用对方当前公钥尝试解密
  ///
  /// [contactUserId] 必须是聊天对方的 userId（不是消息的 senderUserId）
  Future<String> decryptMessage({
    required String encryptedContent,
    required int contactUserId,
    String? contactDeviceId,
  }) async {
    if (encryptedContent.isEmpty) {
      throw ArgumentError('加密内容为空，无法解密');
    }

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

    final deviceId = contactDeviceId ?? AppConfig.defaultDeviceId;
    final version = decoded['v'] as int? ?? 1;

    if (version >= 2) {
      // v2: 使用指纹精确查找密钥
      return _decryptWithFingerprint(
        decoded, contactUserId, deviceId, ivBase64, ciphertextBase64,
      );
    }

    // v1 向后兼容：使用对方当前公钥
    final sessionKey = await _getOrCreateSessionKey(contactUserId, deviceId);
    try {
      return _doDecrypt(sessionKey, ivBase64, ciphertextBase64);
    } catch (e) {
      _logger.w('v1 解密失败，重试: contact=$contactUserId, error=$e');
      await _deleteSessionKey(contactUserId, deviceId);
      final freshKey = await _performECDH(contactUserId, deviceId);
      await _saveSessionKey(contactUserId, deviceId, freshKey);
      return _doDecrypt(freshKey, ivBase64, ciphertextBase64);
    }
  }

  /// v2 解密：根据指纹查找对方在加密时使用的公钥
  Future<String> _decryptWithFingerprint(
    Map<String, dynamic> decoded,
    int contactUserId,
    String deviceId,
    String ivBase64,
    String ciphertextBase64,
  ) async {
    final sfp = decoded['sfp'] as String?;
    final rfp = decoded['rfp'] as String?;

    if (sfp == null || rfp == null) {
      throw const FormatException('v2 消息缺少指纹字段');
    }

    // 判断对方的指纹：我的指纹匹配 sfp 则对方是 rfp，反之亦然
    final myFingerprint = await _getMyKeyFingerprint();
    String contactFingerprint;
    if (sfp == myFingerprint) {
      contactFingerprint = rfp;
    } else if (rfp == myFingerprint) {
      contactFingerprint = sfp;
    } else {
      // 都不匹配 → 我自己的密钥也变了，只能用当前密钥兜底
      _logger.w('v2 解密: 双方指纹均不匹配我的当前指纹, 尝试兜底');
      final sessionKey = await _getOrCreateSessionKey(contactUserId, deviceId);
      return _doDecrypt(sessionKey, ivBase64, ciphertextBase64);
    }

    // 按指纹查找对应的 session key
    final cacheKey = '${contactUserId}_${deviceId}_$contactFingerprint';
    final cachedKey = await _getFingerprintSessionKey(cacheKey);
    if (cachedKey != null) {
      try {
        return _doDecrypt(cachedKey, ivBase64, ciphertextBase64);
      } catch (_) {
        await _deleteFingerprintSessionKey(cacheKey);
      }
    }

    // 缓存未命中或失败：按指纹从服务器获取对方公钥 → ECDH
    final sessionKey = await _performECDHByFingerprint(
      contactUserId, deviceId, contactFingerprint,
    );
    await _saveFingerprintSessionKey(cacheKey, sessionKey);
    return _doDecrypt(sessionKey, ivBase64, ciphertextBase64);
  }

  // ============= 群组密钥加密 =============

  /// 生成随机 AES-256 群组密钥（32 字节）
  Future<Uint8List> generateGroupKey() async {
    final keyPair = await _x25519.newKeyPair();
    final bytes = await keyPair.extractPrivateKeyBytes();
    return Uint8List.fromList(bytes);
  }

  /// 加密群组密钥（用 ECDH 为指定成员加密）
  /// 返回 Base64 编码的加密密钥
  Future<String> encryptGroupKeyForMember({
    required Uint8List groupKey,
    required int memberUserId,
    String? memberDeviceId,
  }) async {
    final sessionKey = await _getOrCreateSessionKey(
      memberUserId,
      memberDeviceId ?? AppConfig.defaultDeviceId,
    );

    final key = encrypt_lib.Key(sessionKey);
    final iv = encrypt_lib.IV.fromSecureRandom(16);
    final encrypter = encrypt_lib.Encrypter(
        encrypt_lib.AES(key, mode: encrypt_lib.AESMode.gcm));

    final encrypted = encrypter.encrypt(
      base64Encode(groupKey),
      iv: iv,
    );

    final result = {
      'iv': iv.base64,
      'ciphertext': encrypted.base64,
    };
    return base64Encode(utf8.encode(jsonEncode(result)));
  }

  /// 解密群组密钥（用 ECDH 从分发者处解密）
  /// 返回 AES-256 群密钥（32 字节）
  Future<Uint8List> decryptGroupKey({
    required String encryptedGroupKey,
    required int distributorUserId,
    String? distributorDeviceId,
  }) async {
    final decoded = jsonDecode(
      utf8.decode(base64Decode(encryptedGroupKey)),
    ) as Map<String, dynamic>;

    final ivBase64 = decoded['iv'] as String;
    final ciphertextBase64 = decoded['ciphertext'] as String;

    final deviceId = distributorDeviceId ?? AppConfig.defaultDeviceId;
    final sessionKey = await _getOrCreateSessionKey(distributorUserId, deviceId);

    String decrypted;
    try {
      decrypted = _doDecrypt(sessionKey, ivBase64, ciphertextBase64);
    } catch (e) {
      // 缓存的会话密钥可能是按分发者旧公钥算的：删掉、按当前公钥重算再试一次
      // （和 v1 消息解密一样）。重算时的网络错误照常抛出，不算「解不开」
      _logger.w('群密钥包裹解密失败，重算会话密钥后重试: distributor=$distributorUserId, error=$e');
      await _deleteSessionKey(distributorUserId, deviceId);
      final freshKey = await _performECDH(distributorUserId, deviceId);
      await _saveSessionKey(distributorUserId, deviceId, freshKey);
      try {
        decrypted = _doDecrypt(freshKey, ivBase64, ciphertextBase64);
      } catch (_) {
        // 用分发者当前公钥重算后仍解不开：这份包裹是给另一把身份钥的
        // （我换过手机没迁移，或分发者包裹时用的钥已经换掉）。单独抛类型，界面据此说明
        throw const GroupKeyUnwrapFailedException();
      }
    }
    return Uint8List.fromList(base64Decode(decrypted));
  }

  /// 使用群密钥加密消息（AES-256-GCM）
  Future<String> encryptGroupMessage({
    required String plaintext,
    required Uint8List groupKey,
  }) async {
    final key = encrypt_lib.Key(groupKey);
    final iv = encrypt_lib.IV.fromSecureRandom(16);
    final encrypter = encrypt_lib.Encrypter(
        encrypt_lib.AES(key, mode: encrypt_lib.AESMode.gcm));

    final encrypted = encrypter.encrypt(plaintext, iv: iv);

    final result = {
      'iv': iv.base64,
      'ciphertext': encrypted.base64,
      'v': 1, // 加密版本标记，区分旧版 Base64 消息
    };
    return base64Encode(utf8.encode(jsonEncode(result)));
  }

  /// 使用群密钥解密消息（AES-256-GCM）
  Future<String> decryptGroupMessage({
    required String encryptedContent,
    required Uint8List groupKey,
  }) async {
    if (encryptedContent.isEmpty) {
      throw ArgumentError('加密内容为空');
    }

    final decoded = jsonDecode(
      utf8.decode(base64Decode(encryptedContent)),
    ) as Map<String, dynamic>;

    final ivBase64 = decoded['iv'] as String?;
    final ciphertextBase64 = decoded['ciphertext'] as String?;

    if (ivBase64 == null || ciphertextBase64 == null) {
      throw const FormatException('加密数据缺少必要字段');
    }

    return _doDecrypt(groupKey, ivBase64, ciphertextBase64);
  }

  /// 保存群密钥到本地 Hive
  Future<void> saveGroupKey(int groupId, Uint8List groupKey, int keyVersion) async {
    final box = Hive.box(AppConfig.keysBox);

    // 保存到版本列表（保留所有版本用于解密旧消息）
    final listKey = '${_keyPrefix}group_keys_$groupId';
    final stored = box.get(listKey);
    List<dynamic> keyList = [];
    if (stored != null) {
      keyList = List<dynamic>.from(jsonDecode(stored) as List);
    }
    // 去重：如果该版本已存在则跳过
    final exists = keyList.any((e) => (e as Map<String, dynamic>)['version'] == keyVersion);
    if (!exists) {
      keyList.add({
        'key': base64Encode(groupKey),
        'version': keyVersion,
        'created_at': DateTime.now().toIso8601String(),
      });
      await box.put(listKey, jsonEncode(keyList));
    }

    // 保存当前（最新）密钥，用于加密新消息
    final currentKey = '${_keyPrefix}group_key_$groupId';
    await box.put(
      currentKey,
      jsonEncode({
        'key': base64Encode(groupKey),
        'version': keyVersion,
        'created_at': DateTime.now().toIso8601String(),
      }),
    );
    _logger.i('群密钥已保存: groupId=$groupId, version=$keyVersion');
  }

  /// 获取当前（最新）群密钥，用于加密新消息
  Future<Uint8List?> getGroupKey(int groupId) async {
    final box = Hive.box(AppConfig.keysBox);
    final key = '${_keyPrefix}group_key_$groupId';
    final stored = box.get(key);
    if (stored == null) return null;

    final data = jsonDecode(stored) as Map<String, dynamic>;
    final keyStr = data['key'] as String?;
    if (keyStr == null) return null;

    return Uint8List.fromList(base64Decode(keyStr));
  }

  /// 获取所有版本的群密钥（用于解密新旧消息）
  Future<List<Uint8List>> getAllGroupKeys(int groupId) async {
    final box = Hive.box(AppConfig.keysBox);
    final listKey = '${_keyPrefix}group_keys_$groupId';
    final stored = box.get(listKey);
    if (stored == null) {
      // 兼容旧数据：只有单个 key
      final single = await getGroupKey(groupId);
      return single != null ? [single] : [];
    }
    final keyList = List<dynamic>.from(jsonDecode(stored) as List);
    return keyList.map((e) {
      final data = e as Map<String, dynamic>;
      return Uint8List.fromList(base64Decode(data['key'] as String));
    }).toList();
  }

  /// 获取群密钥版本
  Future<int> getGroupKeyVersion(int groupId) async {
    final box = Hive.box(AppConfig.keysBox);
    final key = '${_keyPrefix}group_key_$groupId';
    final stored = box.get(key);
    if (stored == null) return 0;

    final data = jsonDecode(stored) as Map<String, dynamic>;
    return (data['version'] as num?)?.toInt() ?? 0;
  }

  /// 删除群密钥（退群时调用）
  Future<void> deleteGroupKey(int groupId) async {
    final box = Hive.box(AppConfig.keysBox);
    await box.delete('${_keyPrefix}group_key_$groupId');
    await box.delete('${_keyPrefix}group_keys_$groupId');
    _logger.i('群密钥已删除: groupId=$groupId');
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

  /// 安全校验短码（SAS）：从两端相同的 session_key 派生一串校验 emoji。
  ///
  /// 两端各自本地计算，显示一致 → 双方的密钥协商未被中间人替换（可当面/口头核对）。
  /// 域分隔：digest = SHA-256("BatTalk-SAS-v1" ‖ session_key)——不直接裸哈希加密密钥；
  /// 原始 session_key 只在本方法内使用、不外泄，仅返回派生出的 emoji（单向、不可逆）。
  /// 取不到共享密钥（如离线且无缓存）时返回 null。
  Future<List<String>?> verificationEmoji(
    int contactUserId, {
    String? contactDeviceId,
    int count = 6,
  }) async {
    try {
      final deviceId = contactDeviceId ?? AppConfig.defaultDeviceId;
      final sessionKey = await _getOrCreateSessionKey(contactUserId, deviceId);
      final input = <int>[...utf8.encode('BatTalk-SAS-v1'), ...sessionKey];
      final digest = crypto.sha256.convert(input).bytes;
      return sasEmojiFromDigest(digest, count: count);
    } catch (e) {
      _logger.w('SAS 校验 emoji 派生失败: $e');
      return null;
    }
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
      final myKeyPair = await loadKeyPair();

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

  /// 执行 ECDH 并返回双方指纹（加密时使用）
  Future<_ECDHResult> _performECDHWithFingerprints(
      int contactUserId, String contactDeviceId) async {
    final myKeyPair = await loadKeyPair();
    final myPublicKey = await myKeyPair.extractPublicKey();
    final myFingerprint = _computeFingerprint(myPublicKey.bytes);

    final bundle = await _keyService.getPreKeyBundle(
      contactUserId,
      deviceId: contactDeviceId,
    );
    final theirPublicKeyBytes =
        base64Decode(bundle['identity_key'] as String);
    final theirFingerprint =
        (bundle['key_fingerprint'] as String?) ??
        _computeFingerprint(theirPublicKeyBytes);
    final theirPublicKey =
        SimplePublicKey(theirPublicKeyBytes, type: KeyPairType.x25519);

    final sharedSecret = await _x25519.sharedSecretKey(
      keyPair: myKeyPair,
      remotePublicKey: theirPublicKey,
    );

    final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
    final derivedKey = await hkdf.deriveKey(
      secretKey: sharedSecret,
      nonce: <int>[],
      info: utf8.encode('SecureChat-SessionKey-v1'),
    );

    final keyBytes = Uint8List.fromList(await derivedKey.extractBytes());

    // 同时更新常规 session key 缓存
    await _saveSessionKey(contactUserId, contactDeviceId, keyBytes);

    return _ECDHResult(
      sessionKey: keyBytes,
      myFingerprint: myFingerprint,
      theirFingerprint: theirFingerprint,
    );
  }

  /// 按指纹执行 ECDH（解密历史消息时使用）
  Future<Uint8List> _performECDHByFingerprint(
      int contactUserId, String contactDeviceId, String fingerprint) async {
    final myKeyPair = await loadKeyPair();

    // 先尝试当前公钥
    try {
      final bundle = await _keyService.getPreKeyBundle(
        contactUserId,
        deviceId: contactDeviceId,
      );
      final currentFp =
          (bundle['key_fingerprint'] as String?) ??
          _computeFingerprint(base64Decode(bundle['identity_key'] as String));

      if (currentFp == fingerprint) {
        _logger.d('指纹匹配当前密钥: contact=$contactUserId, fp=$fingerprint');
        return _doECDH(myKeyPair, base64Decode(bundle['identity_key'] as String));
      }
    } catch (e) {
      _logger.w('获取当前 bundle 失败，跳过: $e');
    }

    // 当前密钥不匹配 → 从服务器查询历史密钥
    _logger.i('按指纹查找历史密钥: contact=$contactUserId, fp=$fingerprint');
    final identityKeyBase64 = await _keyService.getIdentityKeyByFingerprint(
      contactUserId,
      fingerprint: fingerprint,
    );
    return _doECDH(myKeyPair, base64Decode(identityKeyBase64));
  }

  /// 纯 ECDH 计算（给定我的密钥对和对方公钥字节）
  Future<Uint8List> _doECDH(SimpleKeyPair myKeyPair, List<int> theirPublicKeyBytes) async {
    final theirPublicKey =
        SimplePublicKey(theirPublicKeyBytes, type: KeyPairType.x25519);
    final sharedSecret = await _x25519.sharedSecretKey(
      keyPair: myKeyPair,
      remotePublicKey: theirPublicKey,
    );
    final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
    final derivedKey = await hkdf.deriveKey(
      secretKey: sharedSecret,
      nonce: <int>[],
      info: utf8.encode('SecureChat-SessionKey-v1'),
    );
    return Uint8List.fromList(await derivedKey.extractBytes());
  }

  /// 计算公钥指纹：SHA-256 前 8 字节的 hex（与后端 ComputeKeyFingerprint 一致）
  String _computeFingerprint(List<int> publicKeyBytes) {
    final hash = crypto.sha256.convert(publicKeyBytes);
    final first8 = hash.bytes.sublist(0, 8);
    return first8.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// 获取我的当前密钥指纹
  Future<String> _getMyKeyFingerprint() async {
    final keyPair = await loadKeyPair();
    final publicKey = await keyPair.extractPublicKey();
    return _computeFingerprint(publicKey.bytes);
  }

  // ============= 指纹 Session Key 缓存 =============

  /// 按指纹缓存的 session key（用于解密历史消息）
  Future<Uint8List?> _getFingerprintSessionKey(String cacheKey) async {
    final box = Hive.box(AppConfig.sessionsBox);
    final key = '${_keyPrefix}fp_$cacheKey';
    final data = box.get(key);
    if (data == null) return null;
    final parsed = jsonDecode(data) as Map<String, dynamic>;
    final keyStr = parsed['sessionKey'] as String?;
    if (keyStr == null) return null;
    final keyBytes = base64Decode(keyStr);
    return keyBytes.length == 32 ? Uint8List.fromList(keyBytes) : null;
  }

  Future<void> _saveFingerprintSessionKey(String cacheKey, Uint8List sessionKey) async {
    final box = Hive.box(AppConfig.sessionsBox);
    final key = '${_keyPrefix}fp_$cacheKey';
    await box.put(key, jsonEncode({
      'sessionKey': base64Encode(sessionKey),
      'created_at': DateTime.now().toIso8601String(),
    }));
  }

  Future<void> _deleteFingerprintSessionKey(String cacheKey) async {
    final box = Hive.box(AppConfig.sessionsBox);
    await box.delete('${_keyPrefix}fp_$cacheKey');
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

  /// 清除当前用户的常规 session key 缓存（不清除指纹缓存）
  /// 登录时调用，确保下次通信使用最新的 ECDH 派生
  /// 指纹缓存 (fp_ 前缀) 保留，用于解密历史消息
  Future<void> _clearUserSessionCache() async {
    final box = Hive.box(AppConfig.sessionsBox);
    final prefix = _keyPrefix;
    final fpPrefix = '${prefix}fp_';
    final keysToDelete = box.keys
        .where((k) {
          final s = k.toString();
          return s.startsWith(prefix) && !s.startsWith(fpPrefix);
        })
        .toList();
    for (final key in keysToDelete) {
      await box.delete(key);
    }
    if (keysToDelete.isNotEmpty) {
      _logger.i('已清除 ${keysToDelete.length} 个 session key 缓存 (prefix=$prefix)');
    }
  }

  // ============= 密钥写入锁与迁移用的只读辅助 =============

  /// 在身份密钥写入锁内执行 [action]。前一个任务失败不影响后续任务。
  ///
  /// 不可重入：[action] 内不得再调用本方法或 [initializeKeys]，否则死锁。
  Future<T> runWithKeyWriteLock<T>(Future<T> Function() action) {
    final previous = _keyWriteTail;
    final done = Completer<void>();
    _keyWriteTail = done.future;
    return previous.then((_) => action()).whenComplete(done.complete);
  }

  /// 当前初始化的用户 ID（未初始化为 null）
  int? get currentUserId => _userId;

  static const String _uploadPendingSuffix = 'identity_key_upload_pending';

  /// 本机是否有当前账号的身份钥（只读 Hive，不生成）。
  ///
  /// 服务未初始化时抛 [StateError]：未初始化≠本机无钥，不能据此判断要不要迁移。
  bool hasIdentityKey() {
    if (_userId == null) {
      throw StateError('SignalProtocolService 未初始化');
    }
    return Hive.box(AppConfig.keysBox).get('${_keyPrefix}local_keypair') !=
        null;
  }

  /// 已初始化且本机有身份钥：WS、推送跳转、首页可以开始工作。
  bool get isIdentityKeyReady => _userId != null && hasIdentityKey();

  /// 新生成的身份钥还没成功上传到服务器（需要重传）。
  bool get identityKeyUploadPending {
    if (_userId == null) {
      throw StateError('SignalProtocolService 未初始化');
    }
    return Hive.box(AppConfig.keysBox).get('$_keyPrefix$_uploadPendingSuffix') ==
        true;
  }

  /// 当前用户在 keys / sessions box 里的键前缀（如 "prod_u1_"）
  String get keyStoragePrefix => _keyPrefix;

  /// 公钥指纹：SHA-256 前 8 字节的 hex（与后端 ComputeKeyFingerprint 一致）
  String computeKeyFingerprint(List<int> publicKeyBytes) =>
      _computeFingerprint(publicKeyBytes);

  /// 清除内存中的身份密钥缓存和当前用户的常规 session key 缓存
  /// （与 initializeKeys 清的范围一致，指纹缓存保留）。
  /// 本机身份密钥被迁移导入改写或回滚后调用。
  Future<void> invalidateIdentityKeyCaches() async {
    _cachedKeyPair = null;
    await _clearUserSessionCache();
  }

  // ============= X25519 密钥对管理 =============

  /// 读取本机的 X25519 密钥对（只读，不生成）
  /// 私钥只存在本地 Hive，永远不上传
  /// 密钥按 userId 隔离存储，不同账号拥有独立的密钥对
  ///
  /// 本机无钥时抛 [NoIdentityKeyException]。
  ///
  /// 返回的是服务内部缓存的对象，调用方不得 destroy() 或修改；
  /// 需要私钥字节请复制后自行清理。
  Future<SimpleKeyPair> loadKeyPair() async {
    if (_cachedKeyPair != null) return _cachedKeyPair!;

    final box = Hive.box(AppConfig.keysBox);
    final prefixedKey = '${_keyPrefix}local_keypair';

    final stored = box.get(prefixedKey);

    if (stored != null) {
      final data = jsonDecode(stored) as Map<String, dynamic>;
      final privateKeyBytes = base64Decode(data['privateKey'] as String);
      final publicKeyBytes = base64Decode(data['publicKey'] as String);

      _logger.d(
          '从本地加载 X25519 密钥对 (user=$_userId, 公钥: ${base64Encode(publicKeyBytes).substring(0, 8)}...)');
      _cachedKeyPair = SimpleKeyPairData(
        privateKeyBytes,
        publicKey: SimplePublicKey(publicKeyBytes, type: KeyPairType.x25519),
        type: KeyPairType.x25519,
      );
      return _cachedKeyPair!;
    }

    throw NoIdentityKeyException(userId: _userId);
  }

  /// 生成新的 X25519 密钥对并保存到本机
  /// 只能由 [initializeKeys]（allowGenerate: true）调用，加解密路径不得生成密钥
  Future<SimpleKeyPair> _createAndSaveKeyPair() async {
    final box = Hive.box(AppConfig.keysBox);
    final prefixedKey = '${_keyPrefix}local_keypair';
    final uploadPendingKey = '$_keyPrefix$_uploadPendingSuffix';
    // 生成和写盘中间有 await，期间可能已切换账号；只有账号没变才写缓存
    final ownerUserId = _userId;

    _logger.w('本地无 X25519 密钥对 (user=$_userId)，生成新的');
    final keyPair = await _x25519.newKeyPair();
    final privateKeyBytes = await keyPair.extractPrivateKeyBytes();
    final publicKey = await keyPair.extractPublicKey();

    // 钥和「上传未完成」标记一次写入：写钥后被杀，冷启动也知道要重传。
    // 标记放在前面：万一只写进一半，宁可多重传一次，不能有钥没标记
    await box.putAll({
      uploadPendingKey: true,
      prefixedKey: jsonEncode({
        'publicKey': base64Encode(publicKey.bytes),
        'privateKey': base64Encode(privateKeyBytes),
      }),
    });

    _logger.i(
        '已生成新的 X25519 密钥对 (user=$_userId, 公钥: ${base64Encode(publicKey.bytes).substring(0, 8)}...)');
    if (_userId == ownerUserId) _cachedKeyPair = keyPair;
    return keyPair;
  }

  // ============= PreKey 管理 =============

  /// 上传 PreKeys（每个也是 X25519 密钥对）
  ///
  /// 密钥对生成在后台 Isolate 中执行，避免阻塞 UI 线程导致 ANR。
  /// Hive 写入和网络上传仍在主 Isolate 中执行。
  Future<void> _uploadPreKeys(String deviceId, {int? initialCount}) async {
    final count = initialCount ?? AppConfig.preKeyCount;
    final box = Hive.box(AppConfig.keysBox);

    // 在后台 Isolate 中生成所有密钥对（前 count 个是 PreKey，最后 1 个是 signed PreKey）
    final keyDataList = await Isolate.run(
        () => _generatePreKeyPairsInBackground(count));

    final preKeyDataList = keyDataList.sublist(0, count);
    final signedKeyData = keyDataList.last;

    // 批量写入 Hive（按 userId 隔离）
    final hiveEntries = <String, String>{};
    final uploadList = <Map<String, dynamic>>[];
    for (int i = 0; i < preKeyDataList.length; i++) {
      final data = preKeyDataList[i];
      final id = i + 1;
      hiveEntries['${_keyPrefix}prekey_$id'] = data['priv']!;
      uploadList.add({
        'prekey_id': id,
        'public_key': data['pub']!,
      });
    }
    await box.putAll(hiveEntries);

    await _keyService.uploadPreKeys(deviceId: deviceId, preKeys: uploadList);

    // 存储并上传签名 PreKey
    final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await box.put('${_keyPrefix}signed_prekey_1', signedKeyData['priv']!);

    await _keyService.uploadSignedPreKey(
      deviceId: deviceId,
      signedPreKey: {
        'signed_prekey_id': 1,
        'public_key': signedKeyData['pub']!,
        'signature': _signData(base64Decode(signedKeyData['pub']!)),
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

/// ECDH 结果（包含 session key 和双方指纹）
class _ECDHResult {
  final Uint8List sessionKey;
  final String myFingerprint;
  final String theirFingerprint;

  _ECDHResult({
    required this.sessionKey,
    required this.myFingerprint,
    required this.theirFingerprint,
  });
}

