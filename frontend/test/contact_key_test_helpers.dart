// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:convert';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/contact_key_service.dart';
import 'package:bat_talk/services/e2ee/identity_key_record.dart';
import 'package:bat_talk/services/e2ee/message_codec_v3.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/utils/debug_log_buffer.dart';
import 'package:cryptography/cryptography.dart';
import 'package:encrypt/encrypt.dart' as encrypt_lib;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

const env =
    AppConfig.currentEnvironment == AppEnvironment.production ? 'prod' : 'dev';

String prefixOf(int userId) => '${env}_u${userId}_';
String recordKey(int userId, int contactId) =>
    '${prefixOf(userId)}contact_identity_$contactId';
String legacyKey(int userId, int contactId) =>
    '${prefixOf(userId)}${contactId}_${AppConfig.defaultDeviceId}';
String legacyFpKey(int userId, int contactId, String fingerprint) =>
    '${prefixOf(userId)}fp_${contactId}_${AppConfig.defaultDeviceId}_$fingerprint';

/// 测试里的一个人。
class Person {
  final SimpleKeyPair pair;
  final IdentityPublicKey key;

  Person(this.pair, this.key);

  static Future<Person> create() async {
    final pair = await X25519().newKeyPair();
    final bytes = (await pair.extractPublicKey()).bytes;
    return Person(pair, IdentityPublicKey(Uint8List.fromList(bytes)));
  }

  String get fp => key.fingerprint;

  Future<String> storedJson() async => jsonEncode({
        'publicKey': key.base64,
        'privateKey': base64Encode(await pair.extractPrivateKeyBytes()),
      });

  /// 独立实现的会话密钥派生，与旧版客户端一致。
  Future<Uint8List> sessionWith(IdentityPublicKey other) async {
    final shared = await X25519().sharedSecretKey(
      keyPair: pair,
      remotePublicKey: SimplePublicKey(other.bytes, type: KeyPairType.x25519),
    );
    final derived = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: shared,
      nonce: const <int>[],
      info: utf8.encode('SecureChat-SessionKey-v1'),
    );
    return Uint8List.fromList(await derived.extractBytes());
  }

  /// 旧格式密文；[v2] 时带双方指纹。
  Future<String> sealTo(IdentityPublicKey other, String text,
      {bool v2 = true}) async {
    final iv = encrypt_lib.IV.fromSecureRandom(16);
    final encrypted = encrypt_lib.Encrypter(encrypt_lib.AES(
            encrypt_lib.Key(await sessionWith(other)),
            mode: encrypt_lib.AESMode.gcm))
        .encrypt(text, iv: iv);
    return base64Encode(utf8.encode(jsonEncode({
      if (v2) 'v': 2,
      'iv': iv.base64,
      'ciphertext': encrypted.base64,
      if (v2) 'sfp': fp,
      if (v2) 'rfp': other.fingerprint,
    })));
  }

  /// 解开 [other] 发来的私聊消息，v3 和旧格式都行；群密钥包裹只认旧格式。
  Future<String> openFrom(IdentityPublicKey other, String content) async {
    final json = jsonDecode(utf8.decode(base64Decode(content))) as Map;
    if (json['v'] == 3) {
      final envelope = parsePrivateV3(content);
      final opened = await decryptPrivateV3(
        envelope: envelope,
        sessionKey: await sessionWith(other),
        expectedSenderId: envelope.senderId,
        myUserId: envelope.recipientId,
        peerUserId: envelope.senderId,
        expectedMessageType: envelope.messageType,
        expectedSenderFingerprint: other.fingerprint,
        expectedRecipientFingerprint: fp,
      );
      return opened.plaintext;
    }
    return encrypt_lib.Encrypter(encrypt_lib.AES(
            encrypt_lib.Key(await sessionWith(other)),
            mode: encrypt_lib.AESMode.gcm))
        .decrypt(encrypt_lib.Encrypted.fromBase64(json['ciphertext'] as String),
            iv: encrypt_lib.IV.fromBase64(json['iv'] as String));
  }

  /// 解开 [other] 包来的 v3 群密钥，返回 Base64。
  Future<String> unwrapFrom(IdentityPublicKey other, String content,
          {required int groupId,
          required int keyVersion,
          required int from,
          required int to}) async =>
      base64Encode(await unwrapGroupKeyV3(
          content: content,
          sessionKey: await sessionWith(other),
          groupId: groupId,
          keyVersion: keyVersion,
          distributorId: from,
          recipientId: to));
}

/// 不落盘的 box。界面测试里不能用文件 box：假时钟里的写入会占着文件锁不放，
/// 下一条用例就卡死。
Future<Box> openMemoryBox(String name) =>
    Hive.openBox(name, bytes: Uint8List(0));

/// 测试环境没有的原生插件：推送通道直接应答，内购连接一直不返回。
void mockPlugins() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
      const MethodChannel('secure_chat/push'), (_) async => null);
  messenger.setMockMessageHandler(
      'dev.flutter.pigeon.in_app_purchase_android.InAppPurchaseApi.startConnection',
      (_) => Completer<ByteData?>().future);
}

/// 选文件的替身：返回 [path]；[beforeReturn] 模拟选文件期间状态变化。
class FakeFilePicker extends FilePicker {
  FakeFilePicker(this.path, {this.beforeReturn});
  final String path;
  final Future<void> Function()? beforeReturn;
  int calls = 0;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    calls++;
    await beforeReturn?.call();
    return FilePickerResult([PlatformFile(name: 'a.txt', size: 1, path: path)]);
  }
}

/// 切到后台再回来。
void backgroundAndResume(WidgetTester tester) {
  for (final state in const [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

/// 日志里发往 [path] 的请求数（ApiService 每个请求都记日志）。
int requestCount(String path) => DebugLogBuffer.instance.entries
    .where((e) => e.message.contains('请求: ') && e.message.contains(path))
    .length;

/// 把本机标成「服务器当前的钥不是这把」。
Future<void> makeReadOnly(int userId) {
  final signal = SignalProtocolService();
  return signal.markIdentityMismatch(
      userId: userId, localFingerprint: signal.localIdentityFingerprint()!);
}

String legacyCache(Uint8List sessionKey) =>
    jsonEncode({'sessionKey': base64Encode(sessionKey)});

/// 可以随意换公钥的假服务器，记录请求。
class FakeKeySource implements ContactKeySource {
  final Map<int, String> current = {};
  final Map<String, String> byFingerprint = {};
  bool offline = false;

  /// 设了就由它应答，用来控制先后顺序。
  Future<String> Function(int contactUserId)? onCurrent;
  final List<int> currentCalls = [];
  final List<String> fingerprintCalls = [];

  int get calls => currentCalls.length + fingerprintCalls.length;

  @override
  Future<String> currentIdentityKey(int contactUserId) async {
    currentCalls.add(contactUserId);
    if (offline) throw Exception('offline');
    if (onCurrent case final reply?) return reply(contactUserId);
    return current[contactUserId]!;
  }

  @override
  Future<String> identityKeyByFingerprint(
      int contactUserId, String fingerprint) async {
    fingerprintCalls.add(fingerprint);
    if (offline) throw Exception('offline');
    return byFingerprint[fingerprint]!;
  }
}
