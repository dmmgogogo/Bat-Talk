// 身份密钥只在 initializeKeys 里生成；加解密 / ECDH 路径只读本机已有的钥。
//
// 背景：换新手机登录后，如果首页解密消息或拉群密钥时悄悄生成一把新身份钥，
// 之后就没法再从旧手机迁移密钥了。所以这些路径在本机无钥时必须抛
// NoIdentityKeyException，并且不往 keys box 里写任何东西。
//
// 这里不打开 userBox：ApiService 的请求拦截器读不到它会在发出请求前报错，
// 所以整个文件不会真的连服务器。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:encrypt/encrypt.dart' as encrypt_lib;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

const _env =
    AppConfig.currentEnvironment == AppEnvironment.production ? 'prod' : 'dev';

String _prefix(int userId) => '${_env}_u${userId}_';
String _keyPairKey(int userId) => '${_prefix(userId)}local_keypair';

/// 与 SignalProtocolService._computeFingerprint 相同：SHA-256 前 8 字节的 hex
String _fingerprint(List<int> publicKeyBytes) {
  final hash = crypto.sha256.convert(publicKeyBytes);
  return hash.bytes
      .sublist(0, 8)
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
}

/// 与 SignalProtocolService._doECDH 相同的派生
Future<Uint8List> _deriveSessionKey(
    SimpleKeyPair mine, SimplePublicKey theirs) async {
  final shared = await X25519()
      .sharedSecretKey(keyPair: mine, remotePublicKey: theirs);
  final derived = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
    secretKey: shared,
    nonce: <int>[],
    info: utf8.encode('SecureChat-SessionKey-v1'),
  );
  return Uint8List.fromList(await derived.extractBytes());
}

/// 造一条单聊密文；[sfp]/[rfp] 都给时是 v2，否则是不带指纹的 v1
String _cipher(Uint8List sessionKey, String plaintext,
    {String? sfp, String? rfp}) {
  final iv = encrypt_lib.IV.fromSecureRandom(16);
  final encrypter = encrypt_lib.Encrypter(encrypt_lib.AES(
      encrypt_lib.Key(sessionKey),
      mode: encrypt_lib.AESMode.gcm));
  final encrypted = encrypter.encrypt(plaintext, iv: iv);
  return base64Encode(utf8.encode(jsonEncode({
    if (sfp != null && rfp != null) 'v': 2,
    'iv': iv.base64,
    'ciphertext': encrypted.base64,
    if (sfp != null && rfp != null) 'sfp': sfp,
    if (sfp != null && rfp != null) 'rfp': rfp,
  })));
}

/// 往 keys box 预置一把身份钥，返回这把钥
Future<SimpleKeyPair> _seedKeyPair(Box keys, int userId) async {
  final keyPair = await X25519().newKeyPair();
  final publicKey = await keyPair.extractPublicKey();
  await keys.put(
      _keyPairKey(userId),
      jsonEncode({
        'publicKey': base64Encode(publicKey.bytes),
        'privateKey': base64Encode(await keyPair.extractPrivateKeyBytes()),
      }));
  return keyPair;
}

void main() {
  const contactId = 4242;
  final service = SignalProtocolService();
  late Box keys;
  late Box sessions;

  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('bat_talk_identity_key');
    Hive.init(dir.path);
    keys = await Hive.openBox(AppConfig.keysBox);
    sessions = await Hive.openBox(AppConfig.sessionsBox);
  });

  setUp(() async {
    await keys.clear();
    await sessions.clear();
  });

  /// 无钥时调用 [call]：不管它怎么失败，keys box 都不能被写入；
  /// 并且失败原因必须是 NoIdentityKeyException。
  Future<void> expectNoKeyWritten(
      int userId, Future<void> Function() call) async {
    // 服务是单例且缓存密钥对，每个用例换一个 userId 重新初始化
    await service.initialize(
        userId: userId, deviceId: AppConfig.defaultDeviceId);
    expect(keys.get(_keyPairKey(userId)), isNull);

    Object? error;
    try {
      await call();
    } catch (e) {
      error = e;
    }

    // 先无条件断言没有落盘，再看异常类型
    expect(keys.get(_keyPairKey(userId)), isNull,
        reason: '加解密路径在本机无钥时生成并保存了新的身份密钥');
    expect(keys.toMap(), isEmpty, reason: 'keys box 被写入了内容');
    expect(error, isA<NoIdentityKeyException>());
  }

  group('本机无钥：加解密路径不生成密钥', () {
    final dummyKey = Uint8List(32);

    test('解密 v2 单聊消息（先取我的指纹）', () async {
      await expectNoKeyWritten(
        101,
        () => service.decryptMessage(
          encryptedContent: _cipher(dummyKey, 'hi',
              sfp: '0011223344556677', rfp: '8899aabbccddeeff'),
          contactUserId: contactId,
        ),
      );
    });

    test('解密 v1 单聊消息（ECDH 派生会话密钥）', () async {
      await expectNoKeyWritten(
        102,
        () => service.decryptMessage(
          encryptedContent: _cipher(dummyKey, 'hi'),
          contactUserId: contactId,
        ),
      );
    });

    test('解密群密钥', () async {
      await expectNoKeyWritten(
        103,
        () => service.decryptGroupKey(
          encryptedGroupKey: _cipher(dummyKey, base64Encode(dummyKey)),
          distributorUserId: contactId,
        ),
      );
    });

    test('加密单聊消息', () async {
      await expectNoKeyWritten(
        104,
        () => service.encryptMessage(
            plaintext: 'hi', recipientUserId: contactId),
      );
    });

    test('loadKeyPair 直接抛 NoIdentityKeyException', () async {
      await expectNoKeyWritten(105, () => service.loadKeyPair());
    });

    test('派生校验 emoji：返回 null，同样不生成密钥', () async {
      await service.initialize(
          userId: 106, deviceId: AppConfig.defaultDeviceId);
      expect(await service.verificationEmoji(contactId), isNull);
      expect(keys.toMap(), isEmpty);
    });
  });

  test('本机已有钥：解密用的就是那把钥，keys box 前后不变', () async {
    const userId = 201;
    final mine = await _seedKeyPair(keys, userId);
    final myPublicKey = await mine.extractPublicKey();
    final myFp = _fingerprint(myPublicKey.bytes);

    // 对方的钥只在测试里；会话密钥预置进指纹缓存，解密全程不需要网络
    final peer = await X25519().newKeyPair();
    final peerPublicKey = await peer.extractPublicKey();
    final peerFp = _fingerprint(peerPublicKey.bytes);
    final sessionKey = await _deriveSessionKey(mine, peerPublicKey);
    await sessions.put(
        '${_prefix(userId)}fp_${contactId}_${AppConfig.defaultDeviceId}_$peerFp',
        jsonEncode({'sessionKey': base64Encode(sessionKey)}));

    await service.initialize(
        userId: userId, deviceId: AppConfig.defaultDeviceId);
    final keysBefore = Map.of(keys.toMap());
    final sessionsBefore = Map.of(sessions.toMap());

    // 对方发来的 v2 消息：sfp 是对方指纹，rfp 是我的指纹。
    // 只有服务读到的是预置的那把钥（指纹等于 rfp），才会去查对方指纹的缓存并解开；
    // 读到别的钥会走兜底分支去联网，解不出明文。
    final plaintext = await service.decryptMessage(
      encryptedContent:
          _cipher(sessionKey, '同一把钥', sfp: peerFp, rfp: myFp),
      contactUserId: contactId,
    );
    expect(plaintext, '同一把钥');

    final loaded = await service.loadKeyPair();
    expect((await loaded.extractPublicKey()).bytes, myPublicKey.bytes);
    expect(await loaded.extractPrivateKeyBytes(),
        await mine.extractPrivateKeyBytes());

    expect(keys.toMap(), keysBefore);
    expect(sessions.toMap(), sessionsBefore);
  });

  group('initializeKeys', () {
    test('本机无钥时生成并落盘，之后加解密路径读到的就是这把钥', () async {
      const userId = 301;
      await service.initialize(
          userId: userId, deviceId: AppConfig.defaultDeviceId);

      // 上传需要网络，这里会失败；只验证到「生成并落盘」为止
      // （密钥先落盘再上传，上传失败钥仍留在本机，与改动前一致）
      Object? uploadError;
      try {
        await service.initializeKeys(
            deviceId: AppConfig.defaultDeviceId, allowGenerate: true);
      } catch (e) {
        uploadError = e;
      }
      expect(uploadError, isNotNull, reason: '测试里不该真的连上服务器');
      expect(uploadError, isNot(isA<NoIdentityKeyException>()));

      final stored = keys.get(_keyPairKey(userId)) as String?;
      expect(stored, isNotNull, reason: 'initializeKeys 在无钥时没有生成密钥');
      final data = jsonDecode(stored!) as Map<String, dynamic>;
      final publicKeyBytes = base64Decode(data['publicKey'] as String);
      expect(publicKeyBytes, hasLength(32));
      expect(base64Decode(data['privateKey'] as String), hasLength(32));
      // 上传失败：「上传未完成」标记留着，冷启动据此重传
      expect(service.identityKeyUploadPending, isTrue);

      // 重新初始化清掉内存缓存，确认从盘上读回的是同一把
      await service.initialize(
          userId: userId, deviceId: AppConfig.defaultDeviceId);
      final loaded = await service.loadKeyPair();
      expect((await loaded.extractPublicKey()).bytes, publicKeyBytes);
    });

    test('不带 allowGenerate 时本机无钥只抛 NoIdentityKeyException，不生成', () async {
      const userId = 303;
      await service.initialize(
          userId: userId, deviceId: AppConfig.defaultDeviceId);
      final before = keys.toMap();
      await expectLater(
          service.initializeKeys(deviceId: AppConfig.defaultDeviceId),
          throwsA(isA<NoIdentityKeyException>()));
      expect(keys.toMap(), before);
      expect(service.hasIdentityKey(), isFalse);
    });

    test('本机已有钥时沿用，不重新生成', () async {
      const userId = 302;
      await _seedKeyPair(keys, userId);
      final before = keys.get(_keyPairKey(userId));
      await service.initialize(
          userId: userId, deviceId: AppConfig.defaultDeviceId);

      try {
        await service.initializeKeys(deviceId: AppConfig.defaultDeviceId);
      } catch (_) {
        // 上传失败，同上
      }

      expect(keys.get(_keyPairKey(userId)), before);
    });

    // 盘上的钥损坏时不能当成「无钥」去生成新钥覆盖：原值可能还能人工修复，
    // 覆盖了就再也没法从旧手机迁移。loadKeyPair 对损坏数据抛解析异常（不是
    // NoIdentityKeyException），initializeKeys 原样抛出、不进生成分支。
    // 测试里没有网络，initializeKeys 本来就会失败，起区分作用的是盒内原值逐字不变。
    const corrupted = <String, String>{
      '不是 JSON': 'not json {',
      '空字符串': '',
      'JSON 是 null': 'null',
      'JSON 是数组': '[1, 2]',
      '缺 privateKey': '{"publicKey": "AAAA"}',
      '缺 publicKey': '{"privateKey": "AAAA"}',
      'privateKey 不是字符串': '{"publicKey": "AAAA", "privateKey": 1}',
      'privateKey 不是合法 base64': '{"publicKey": "AAAA", "privateKey": "@@@"}',
    };
    var corruptUserId = 400;
    corrupted.forEach((name, raw) {
      final userId = ++corruptUserId;
      test('本机钥损坏（$name）时不生成新钥覆盖', () async {
        await keys.put(_keyPairKey(userId), raw);
        await service.initialize(
            userId: userId, deviceId: AppConfig.defaultDeviceId);

        Object? loadError;
        try {
          await service.loadKeyPair();
        } catch (e) {
          loadError = e;
        }
        expect(loadError, isNotNull);
        expect(loadError, isNot(isA<NoIdentityKeyException>()),
            reason: '损坏的钥被当成了无钥');

        Object? initError;
        try {
          await service.initializeKeys(
              deviceId: AppConfig.defaultDeviceId, allowGenerate: true);
        } catch (e) {
          initError = e;
        }
        expect(keys.get(_keyPairKey(userId)), raw,
            reason: 'initializeKeys 覆盖了损坏的本机密钥');
        expect(keys.length, 1, reason: 'keys box 被写入了别的内容');
        expect(initError, isNotNull);
        expect(initError, isNot(isA<NoIdentityKeyException>()));
      });
    });
  });
}
