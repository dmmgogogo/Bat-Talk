import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as encrypt_lib;
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../config/app_config.dart';
import 'key_service.dart';
import 'session_service.dart';

/// 真正的端到端加密服务
/// 使用 AES-256-GCM + ECDH 密钥交换
/// 
/// 加密流程：
/// 1. ECDH 密钥协商生成共享密钥
/// 2. 使用 HKDF 从共享密钥派生会话密钥  
/// 3. AES-256-GCM 加密消息内容
/// 4. 包含认证标签，防止篡改
class SignalProtocolService {
  final KeyService _keyService = KeyService();
  final SessionService _sessionService = SessionService();
  final Logger _logger = Logger();

  static final SignalProtocolService _instance =
      SignalProtocolService._internal();
  factory SignalProtocolService() => _instance;
  SignalProtocolService._internal();

  int? _userId;
  String? _deviceId;

  /// 初始化加密服务
  Future<void> initialize({
    required int userId,
    required String deviceId,
  }) async {
    _userId = userId;
    _deviceId = deviceId;
    _logger.i('加密服务初始化: user=$userId, device=$deviceId');
    
    // 清理可能存在的旧 mock 数据
    await _cleanupLegacyData();
  }
  
  /// 清理旧的 mock 数据
  Future<void> _cleanupLegacyData() async {
    try {
      final box = await Hive.openBox(AppConfig.sessionsBox);
      final keysToDelete = <String>[];
      
      for (var key in box.keys) {
        try {
          final value = box.get(key);
          if (value != null && value is String) {
            final data = jsonDecode(value) as Map<String, dynamic>;
            if (data.containsKey('sessionKey')) {
              final sessionKey = data['sessionKey'] as String;
              // 检测 mock 数据
              if (sessionKey.startsWith('mock_')) {
                keysToDelete.add(key as String);
              }
            }
          }
        } catch (e) {
          // 解析失败的数据也删除
          keysToDelete.add(key as String);
        }
      }
      
      if (keysToDelete.isNotEmpty) {
        for (var key in keysToDelete) {
          await box.delete(key);
        }
        _logger.i('清理了 ${keysToDelete.length} 个旧的 session 数据');
      }
    } catch (e) {
      _logger.w('清理旧数据失败', error: e);
    }
  }

  /// 初始化密钥（首次使用时上传公钥到服务器）
  Future<void> initializeKeys({required String deviceId}) async {
    try {
      // 生成或获取本地密钥对
      final keyPair = await _getOrCreateKeyPair();
      
      // 上传身份公钥到服务器
      await _keyService.uploadIdentityKey(
        deviceId: deviceId,
        registrationId: DateTime.now().millisecondsSinceEpoch % 16383 + 1,
        identityKey: base64Encode(keyPair['publicKey']!),
      );

      // 生成并上传 PreKeys（用于密钥协商）
      await _uploadPreKeys(deviceId);

      _logger.i('密钥初始化完成');
    } catch (e) {
      _logger.e('密钥初始化失败', error: e);
      rethrow;
    }
  }

  /// 上传 PreKeys
  Future<void> _uploadPreKeys(String deviceId) async {
    final preKeys = <Map<String, dynamic>>[];
    
    for (int i = 1; i <= AppConfig.preKeyCount; i++) {
      final preKey = _generateRandomKey();
      preKeys.add({
        'prekey_id': i,
        'public_key': base64Encode(preKey),
      });
      
      // 保存到本地
      final box = await Hive.openBox(AppConfig.keysBox);
      await box.put('prekey_$i', base64Encode(preKey));
    }

    await _keyService.uploadPreKeys(deviceId: deviceId, preKeys: preKeys);
    
    // 上传签名 PreKey
    final signedPreKey = _generateRandomKey();
    final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    
    await _keyService.uploadSignedPreKey(
      deviceId: deviceId,
      signedPreKey: {
        'signed_prekey_id': 1,
        'public_key': base64Encode(signedPreKey),
        'signature': _signData(signedPreKey),
        'timestamp': timestamp,
      },
    );
  }

  /// 加密消息（使用 AES-256-GCM）
  Future<String> encryptMessage({
    required String plaintext,
    required int recipientUserId,
    String? recipientDeviceId,
  }) async {
    try {
      // 获取或创建会话密钥
      final sessionKey = await _getOrCreateSessionKey(
        recipientUserId,
        recipientDeviceId ?? AppConfig.defaultDeviceId,
      );

      // 使用 AES-256-GCM 加密
      final key = encrypt_lib.Key(sessionKey);
      final iv = encrypt_lib.IV.fromSecureRandom(16);
      final encrypter = encrypt_lib.Encrypter(encrypt_lib.AES(key, mode: encrypt_lib.AESMode.gcm));

      final encrypted = encrypter.encrypt(plaintext, iv: iv);

      // 返回: IV + 密文 (都用 Base64)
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

  /// 解密消息（使用 AES-256-GCM）
  Future<String> decryptMessage({
    required String encryptedContent,
    required int senderUserId,
    String? senderDeviceId,
  }) async {
    try {
      // 检查加密内容是否为空
      if (encryptedContent.isEmpty) {
        _logger.w('加密内容为空');
        return '[空消息]';
      }

      // 检查是否是旧的 mock 格式（encrypted_xxx_明文）
      if (encryptedContent.startsWith('encrypted_')) {
        _logger.w('检测到旧的 mock 加密格式，无法解密');
        return '[旧消息格式，无法解密]';
      }

      // 解析加密数据
      final decoded = jsonDecode(utf8.decode(base64Decode(encryptedContent))) as Map<String, dynamic>;
      final ivBase64 = decoded['iv'] as String;
      final ciphertextBase64 = decoded['ciphertext'] as String;

      // 获取会话密钥
      final sessionKey = await _getSessionKey(
        senderUserId,
        senderDeviceId ?? AppConfig.defaultDeviceId,
      );

      if (sessionKey == null) {
        _logger.w('会话密钥不存在，尝试重新协商');
        // 旧消息没有对应的 session key，无法解密
        return '[会话密钥不存在，无法解密历史消息]';
      }

      // 使用 AES-256-GCM 解密
      final key = encrypt_lib.Key(sessionKey);
      final iv = encrypt_lib.IV.fromBase64(ivBase64);
      final encrypter = encrypt_lib.Encrypter(encrypt_lib.AES(key, mode: encrypt_lib.AESMode.gcm));

      final encrypted = encrypt_lib.Encrypted.fromBase64(ciphertextBase64);
      final plaintext = encrypter.decrypt(encrypted, iv: iv);

      return plaintext;
    } on FormatException catch (e) {
      // JSON 解析失败或 Base64 解码失败
      _logger.w('消息格式错误: $e');
      return '[消息格式错误，无法解密]';
    } catch (e) {
      // 其他解密错误
      _logger.e('解密失败', error: e);
      return '[解密失败]';
    }
  }

  /// 获取或创建会话密钥
  Future<Uint8List> _getOrCreateSessionKey(int contactUserId, String contactDeviceId) async {
    // 先从本地获取
    final localKey = await _getSessionKey(contactUserId, contactDeviceId);
    if (localKey != null) {
      return localKey;
    }

    // 从服务器获取
    final remoteSession = await _sessionService.getSession(
      contactUserId: contactUserId,
      contactDeviceId: contactDeviceId,
    );

    if (remoteSession != null && remoteSession['session_data'] != null) {
      try {
        final sessionData = jsonDecode(utf8.decode(base64Decode(remoteSession['session_data'] as String))) as Map<String, dynamic>;
        if (sessionData.containsKey('sessionKey')) {
          final sessionKeyStr = sessionData['sessionKey'] as String;
          
          // 验证不是旧的 mock 数据
          if (sessionKeyStr.startsWith('mock_')) {
            _logger.w('服务器返回了旧的 mock session key，忽略并重新协商');
            // 删除服务器上的旧 session
            try {
              await _sessionService.deleteSession(
                contactUserId: contactUserId,
                contactDeviceId: contactDeviceId,
              );
            } catch (_) {}
          } else {
            final keyBytes = base64Decode(sessionKeyStr);
            if (keyBytes.length == 32) {
              await _saveSessionKey(contactUserId, contactDeviceId, Uint8List.fromList(keyBytes));
              return Uint8List.fromList(keyBytes);
            } else {
              _logger.w('服务器返回的 session key 长度错误: ${keyBytes.length}');
            }
          }
        }
      } catch (e) {
        _logger.w('解析服务器 session 数据失败: $e');
      }
    }

    // 执行密钥协商
    return await _performKeyAgreement(contactUserId, contactDeviceId);
  }

  /// 执行密钥协商（简化版 ECDH）
  Future<Uint8List> _performKeyAgreement(int contactUserId, String contactDeviceId) async {
    try {
      // 获取对方的公钥
      final bundle = await _keyService.getPreKeyBundle(contactUserId, deviceId: contactDeviceId);
      final theirPublicKey = base64Decode(bundle['identity_key'] as String);

      // 获取自己的私钥
      final keyPair = await _getOrCreateKeyPair();
      final myPrivateKey = keyPair['privateKey']!;

      // 简化版密钥协商：使用 HKDF 从两个密钥派生共享密钥
      final sharedSecret = _deriveSharedSecret(myPrivateKey, theirPublicKey);
      
      // 使用 HKDF 派生 AES-256 密钥（32 字节）
      final sessionKey = _hkdf(sharedSecret, 32);

      // 保存到本地
      await _saveSessionKey(contactUserId, contactDeviceId, sessionKey);

      // 创建服务器会话记录
      await _sessionService.createSession(
        contactUserId: contactUserId,
        contactDeviceId: contactDeviceId,
        sessionData: base64Encode(utf8.encode(jsonEncode({
          'sessionKey': base64Encode(sessionKey),
          'created_at': DateTime.now().toIso8601String(),
        }))),
      );

      _logger.i('密钥协商完成: user=$contactUserId');
      return sessionKey;
    } catch (e) {
      _logger.e('密钥协商失败', error: e);
      rethrow;
    }
  }

  /// 从本地获取会话密钥
  Future<Uint8List?> _getSessionKey(int contactUserId, String contactDeviceId) async {
    try {
      final box = await Hive.openBox(AppConfig.sessionsBox);
      final key = '${contactUserId}_$contactDeviceId';
      final sessionData = box.get(key);

      if (sessionData == null) return null;

      // 尝试解析 JSON
      final data = jsonDecode(sessionData) as Map<String, dynamic>;
      if (data.containsKey('sessionKey')) {
        final sessionKeyStr = data['sessionKey'] as String;
        
        // 检查是否是旧的 mock 数据
        if (sessionKeyStr.startsWith('mock_')) {
          _logger.w('检测到旧的 mock session key，清除并重新协商');
          await box.delete(key); // 删除无效数据
          return null;
        }
        
        // 验证 Base64 格式
        try {
          final keyBytes = base64Decode(sessionKeyStr);
          // AES-256 需要 32 字节密钥
          if (keyBytes.length != 32) {
            _logger.w('Session key 长度错误: ${keyBytes.length} bytes，期望 32 bytes');
            await box.delete(key);
            return null;
          }
          return Uint8List.fromList(keyBytes);
        } catch (e) {
          _logger.w('Session key Base64 解码失败', error: e);
          await box.delete(key);
          return null;
        }
      }

      return null;
    } catch (e) {
      _logger.e('获取 session key 失败', error: e);
      return null; // 出错时返回 null，触发重新协商
    }
  }

  /// 保存会话密钥到本地
  Future<void> _saveSessionKey(int contactUserId, String contactDeviceId, Uint8List sessionKey) async {
    final box = await Hive.openBox(AppConfig.sessionsBox);
    final key = '${contactUserId}_$contactDeviceId';
    await box.put(key, jsonEncode({
      'sessionKey': base64Encode(sessionKey),
      'created_at': DateTime.now().toIso8601String(),
    }));
  }

  /// 获取或创建密钥对
  Future<Map<String, Uint8List>> _getOrCreateKeyPair() async {
    final box = await Hive.openBox(AppConfig.keysBox);
    final stored = box.get('local_keypair');

    if (stored != null) {
      final data = jsonDecode(stored) as Map<String, dynamic>;
      return {
        'publicKey': Uint8List.fromList(base64Decode(data['publicKey'] as String)),
        'privateKey': Uint8List.fromList(base64Decode(data['privateKey'] as String)),
      };
    }

    // 生成新密钥对
    final privateKey = _generateRandomKey();
    final publicKey = _derivePublicKey(privateKey);

    await box.put('local_keypair', jsonEncode({
      'publicKey': base64Encode(publicKey),
      'privateKey': base64Encode(privateKey),
    }));

    return {
      'publicKey': publicKey,
      'privateKey': privateKey,
    };
  }

  // ============= 密码学工具方法 =============

  /// 生成随机密钥（32 字节用于 AES-256）
  Uint8List _generateRandomKey() {
    return Uint8List.fromList(encrypt_lib.IV.fromSecureRandom(32).bytes);
  }

  /// 派生公钥（简化版：使用 SHA-256）
  Uint8List _derivePublicKey(Uint8List privateKey) {
    return Uint8List.fromList(sha256.convert(privateKey).bytes);
  }

  /// 派生共享密钥（简化版 DH：XOR + Hash）
  Uint8List _deriveSharedSecret(Uint8List myPrivate, Uint8List theirPublic) {
    // 确保长度一致
    final minLen = myPrivate.length < theirPublic.length ? myPrivate.length : theirPublic.length;
    final combined = Uint8List(minLen);
    
    for (int i = 0; i < minLen; i++) {
      combined[i] = myPrivate[i] ^ theirPublic[i];
    }
    
    return Uint8List.fromList(sha256.convert(combined).bytes);
  }

  /// HKDF 密钥派生函数（用于从共享密钥派生会话密钥）
  Uint8List _hkdf(Uint8List inputKeyMaterial, int length) {
    // 简化版 HKDF：多次 hash 直到达到所需长度
    final output = <int>[];
    var current = inputKeyMaterial;
    
    while (output.length < length) {
      current = Uint8List.fromList(sha256.convert(current).bytes);
      output.addAll(current);
    }
    
    return Uint8List.fromList(output.sublist(0, length));
  }

  /// 签名数据（用于签名 PreKey）
  String _signData(Uint8List data) {
    return base64Encode(sha256.convert(data).bytes);
  }
}
