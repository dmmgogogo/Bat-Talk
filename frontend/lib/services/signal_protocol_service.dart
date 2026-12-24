// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:encrypt/encrypt.dart' as encrypt_lib;
import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../config/app_config.dart';
import '../models/group_model.dart';
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import 'contact_key_service.dart';
import 'e2ee/e2ee_exceptions.dart';
import 'e2ee/e2ee_flags.dart';
import 'e2ee/identity_key_record.dart';
import 'e2ee/message_codec_v3.dart';
import 'key_service.dart';
import 'message_id_ledger.dart';
import 'chat_drafts.dart';
import 'unsent_messages.dart';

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
/// 新密钥只在 [SignalProtocolService.generateIdentityKey] 里生成。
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

/// 群密钥包裹解不开，而且分发者的公钥有未确认的变更：确认后可以重试。
class GroupKeyDistributorChangedException implements Exception {
  final int distributorUserId;

  const GroupKeyDistributorChangedException(this.distributorUserId);

  @override
  String toString() => 'Distributor identity key changed';
}

/// 群密钥的分发者既不是已验证的联系人，本机也没有主动联系过他：不能自动接受，
/// 要用户先确认。
class GroupKeyDistributorUnknownException implements Exception {
  final int distributorUserId;

  /// 已有公钥记录时，记录里解开了包裹的那把公钥；没有记录时为 null。
  final IdentityPublicKey? recordedKey;

  const GroupKeyDistributorUnknownException(this.distributorUserId,
      {this.recordedKey});

  @override
  String toString() => 'Distributor is not trusted yet';
}

/// 收到的群密钥与本机另一个群的相同：可能是把甲群的包裹重放到了乙群，也可能两个群的
/// 密钥被调换过。拒绝保存，两个群都停止发送，等用户处理
/// （见 [SignalProtocolService.discardLaterGroupKey]）。
class GroupKeyReusedException implements Exception {
  const GroupKeyReusedException();

  @override
  // 发送失败提示条会直接拼接 toString()，所以这里返回当前语言的文案
  String toString() => _localizedText('group_key_reused');
}

/// 要求对方已验证，但他现在不是（见 [SignalProtocolService.encryptGroupKeyForMember]）。
class ContactNotVerifiedException implements Exception {
  const ContactNotVerifiedException();

  @override
  String toString() => 'Contact is not verified';
}

/// 消息的密钥指纹与联系人已记录的公钥都对不上，本机没有自动解密。
///
/// 用户主动查看时用 [SignalProtocolService.decryptWithUnconfirmedKey]。
class UnconfirmedKeyException implements Exception {
  const UnconfirmedKeyException();

  @override
  String toString() => 'Message encrypted with an unconfirmed key';
}

/// 私聊消息的解密结果。
class DecryptedMessage {
  final String text;

  /// 用不在公钥记录里的钥解开的（升级前的缓存，或用户主动查看）。
  /// 显示时必须一直标注「密钥未经确认」。
  final bool unconfirmedKey;

  /// v3 消息的 mid（Base64），去重用；旧格式为 null。
  final String? mid;

  const DecryptedMessage(this.text,
      {this.unconfirmedKey = false, this.mid});
}

/// 同一个 mid 已经有 ID 更小的一条：是服务器重放的，不显示。
class DuplicateMessageException implements Exception {
  const DuplicateMessageException();

  @override
  String toString() => 'Duplicate message';
}

/// 群密钥包裹是旧格式，但只有版本 1 可以用旧格式：它不绑定群和版本，可能是重放的。
class GroupKeyLegacyWrapException implements Exception {
  const GroupKeyLegacyWrapException();

  @override
  String toString() => 'Legacy group key wrapping is not accepted';
}

/// 群消息的解密结果，见 [SignalProtocolService.openGroupMessage]。
class GroupMessageContent {
  /// 明文；[unencrypted]、[duplicate] 都为 false 而它是 null 时表示解不开。
  final String? text;

  /// 根本不是加密格式：来源无法确认，不能当普通消息显示。
  final bool unencrypted;

  /// 服务器重放的，不显示。
  final bool duplicate;

  final String? mid;

  /// 本机已有更高版本的群密钥，之后发的消息还在用旧版本。
  final bool oldKey;

  const GroupMessageContent({
    this.text,
    this.unencrypted = false,
    this.duplicate = false,
    this.mid,
    this.oldKey = false,
  });
}

/// 本机身份钥当前不能用来发送（见 [SignalProtocolService.identityReadOnly]）。
class IdentityReadOnlyException implements Exception {
  const IdentityReadOnlyException();

  @override
  // 发送失败提示条会直接拼接 toString()，所以这里返回当前语言的文案
  String toString() => _localizedText('identity_read_only');
}

String _localizedText(String key) {
  var language = AppLanguage.en;
  if (Hive.isBoxOpen(AppConfig.settingsBox)) {
    language = AppLanguageNotifier.currentLanguage();
  }
  return AppText(language).t(key);
}

/// 身份钥操作进行中切换了账号或退出了登录，操作已中止。
class IdentityAccountChangedException implements Exception {
  const IdentityAccountChangedException();

  @override
  String toString() => 'Account changed during identity key operation';
}

/// 身份钥「待上传」标记的内容，与新钥一次写入，重传时原样使用。
class PendingIdentityUpload {
  /// 生成时服务器的指纹，服务器没有钥时为空串。
  /// null 表示旧版本留下的标记（只有布尔值）或内容损坏：不知道期望值，
  /// 必须先查服务器指纹，不能直接上传。
  final String? expectedFingerprint;

  /// 用户选择了重置身份：上传需要登录密码。
  final bool reset;

  const PendingIdentityUpload({
    required this.expectedFingerprint,
    this.reset = false,
  });

  String encode() => jsonEncode(
      {'expected_fingerprint': expectedFingerprint, 'reset': reset});

  static PendingIdentityUpload? decode(dynamic raw) {
    if (raw == null || raw == false) return null;
    if (raw is String) {
      try {
        final data = jsonDecode(raw) as Map<String, dynamic>;
        return PendingIdentityUpload(
          expectedFingerprint: data['expected_fingerprint'] as String,
          reset: data['reset'] as bool,
        );
      } catch (_) {
        // 落到下面按「不知道期望值」处理
      }
    }
    return const PendingIdentityUpload(expectedFingerprint: null);
  }
}

/// 端到端加密服务
/// 使用 X25519 ECDH + HKDF + AES-256-GCM
///
/// 标准 ECDH 密钥交换流程：
/// 1. 每个用户生成 X25519 密钥对，私钥保存本地，公钥上传服务器
/// 2. 会话密钥 = HKDF(X25519(我的私钥, 对方公钥))，双方算出的相同
/// 3. 对方公钥只用本机已记录的（见 [ContactKeyService]），服务器换钥要用户确认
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

  /// 存储前缀用的用户。退出后 [_userId] 清空，这个留着：到登录页打开之前，旧页面还会
  /// 读本机记录。
  int? _storageUserId;

  /// 内存缓存的密钥对，避免每次解密都从 Hive 读取
  SimpleKeyPair? _cachedKeyPair;

  /// 身份密钥写入锁的队尾：generateIdentityKey 的「查无钥→生成→写盘」和
  /// 换机迁移的导入写入都排在这条链上，互不交错。
  Future<void> _keyWriteTail = Future.value();

  /// 按 环境+userId 隔离的 Hive key 前缀
  /// 开发服 userId=1 → "dev_u1_"，正式服 userId=1 → "prod_u1_"
  /// 避免不同环境相同 userId 的密钥冲突
  String get _keyPrefix {
    assert(_storageUserId != null, 'SignalProtocolService 未初始化，请先调用 initialize()');
    const env = AppConfig.currentEnvironment == AppEnvironment.production
        ? 'prod'
        : 'dev';
    return '${env}_u${_storageUserId}_';
  }

  /// 联系人公钥记录和会话密钥。取会话密钥只能走这里。
  late final ContactKeyService contactKeys = ContactKeyService(
    currentUserId: () => _userId,
    storagePrefix: () => _keyPrefix,
    loadKeyPair: loadKeyPair,
  );

  static final SignalProtocolService _instance =
      SignalProtocolService._internal();
  factory SignalProtocolService() => _instance;
  SignalProtocolService._internal();

  /// 退出登录时调用，之后 [currentUserId] 为 null，直到下次 [initialize]：
  /// 还在排队的发送、同步、加密据此停下。当前已经不是 [userId] 时什么都不做。
  void endSession(int userId) {
    UnsentMessages.clear();
    ChatDrafts.clear();
    if (_userId != userId) return;
    _userId = null;
    _cachedKeyPair = null;
    contactKeys.clearMemoryCache();
  }

  /// 初始化加密服务
  Future<void> initialize({
    required int userId,
    required String deviceId,
  }) async {
    if (_storageUserId != userId) ChatDrafts.clear();
    _userId = _storageUserId = userId;
    _cachedKeyPair = null;
    contactKeys.clearMemoryCache();
    identityMismatchNotifier.value = identityMismatch;
    _logger.i('加密服务初始化: user=$userId, device=$deviceId, keyPrefix=$_keyPrefix');
  }

  /// 是否发送 v3，默认是编译期常量 [kSendV3]，只有测试可以改。
  @visibleForTesting
  bool sendV3 = kSendV3;

  static const _ledger = MessageIdLedger();

  /// 外层的版本号；没有 `v` 字段按 1 处理，读不出来返回 null。
  /// 只看字段，不靠解密失败来猜。
  static int? messageVersion(String content) {
    try {
      final v = (jsonDecode(utf8.decode(base64Decode(content))) as Map)['v'];
      return v == null ? 1 : v as int;
    } catch (_) {
      return null;
    }
  }

  static bool isV3(String content) => messageVersion(content) == 3;

  /// 重发同一条时传原来的 [mid]，接收方据此去重。
  ///
  /// 加密私聊消息。[sendV3] 关闭时是 v2：嵌入双方密钥指纹 (sfp/rfp)，解密时据此找公钥。
  ///
  /// [messageType] 会绑进 v3 密文，必须与发送时告诉服务器的一致；
  /// 不传表示通话记录（call_screen.dart 的调用）。
  /// 联系人公钥有未确认的变更时抛 [IdentityKeyChangedException]。
  Future<String> encryptMessage({
    required String plaintext,
    required int recipientUserId,
    int messageType = AppConfig.messageTypeCall,
    Uint8List? mid,
  }) async {
    ensureIdentityWritable();
    try {
      final myId = _userId;
      final prefix = _keyPrefix;
      final session = await contactKeys.sessionForSending(recipientUserId);
      if (sendV3) {
        mid ??= newMessageId();
        // 先登记再加密：之后拉取到同一个 mid 才能认出是这一条
        await _ledger.registerSent(
            prefix, 'c$recipientUserId', myId!, base64Encode(mid));
        return await encryptPrivateV3(
          plaintext: plaintext,
          sessionKey: session.sessionKey,
          senderId: myId,
          recipientId: recipientUserId,
          messageType: messageType,
          mid: mid,
          senderFingerprint: session.myKey.fingerprint,
          recipientFingerprint: session.contactKey.fingerprint,
        );
      }

      final key = encrypt_lib.Key(session.sessionKey);
      final iv = encrypt_lib.IV.fromSecureRandom(16);
      final encrypter = encrypt_lib.Encrypter(
          encrypt_lib.AES(key, mode: encrypt_lib.AESMode.gcm));

      final encrypted = encrypter.encrypt(plaintext, iv: iv);

      final result = {
        'v': 2,
        'iv': iv.base64,
        'ciphertext': encrypted.base64,
        'sfp': session.myKey.fingerprint,
        'rfp': session.contactKey.fingerprint,
      };

      return base64Encode(utf8.encode(jsonEncode(result)));
    } catch (e) {
      _logger.e('加密失败', error: e);
      rethrow;
    }
  }

  /// 解密私聊消息，按外层的版本字段选格式，失败不换另一种格式再试。
  ///
  /// [contactUserId] 必须是聊天对方的 userId（不是消息的发送者）。
  /// [senderUserId]、[messageType] 取服务器标明的值，v3 会核对。只有会话列表预览的
  /// [senderUserId] 可以是 null：旧后端不返回发送者，这时只要求是会话双方之一。
  ///
  /// v3 解开后按 mid 去重：[messageId] 是服务端 ID，没有时（WebSocket 推送）靠
  /// [messageKey] 认出同一条，不是该显示的那条时抛 [DuplicateMessageException]。
  /// 两个都是 null 表示不知道是哪一条，不登记也不去重。
  ///
  /// 旧格式：
  /// - v2（有 sfp/rfp）: 按指纹在已记录的公钥里找
  /// - v1（无指纹）: 逐把试已记录的公钥
  ///
  /// 有公钥记录就不联网；没有记录时先联网做首次记录。取不到公钥（或 [localOnly]
  /// 为 true，不联网）时，旧缓存能解开的照样解开，但标为密钥未确认，解不开就抛异常。
  /// 指纹对不上任何已记录的公钥抛 [UnconfirmedKeyException]。
  Future<DecryptedMessage> decryptMessage({
    required String encryptedContent,
    required int contactUserId,
    required int? senderUserId,
    required int messageType,
    required int? messageId,
    required String? messageKey,
    bool localOnly = false,
  }) async {
    final prefix = _keyPrefix;
    if (!isV3(encryptedContent)) {
      return _decryptLegacy(
          encryptedContent: encryptedContent,
          contactUserId: contactUserId,
          localOnly: localOnly);
    }

    final envelope = parsePrivateV3(encryptedContent);
    final sender = senderUserId ?? envelope.senderId;
    if (localOnly && !contactKeys.hasRecord(contactUserId)) {
      throw StateError('没有联系人公钥记录');
    }
    final session = await contactKeys.findRecordedSession(
        contactUserId, _contactFingerprintV3(envelope));
    if (session == null) throw const UnconfirmedKeyException();
    final opened = await _openPrivateV3(
        envelope, session, contactUserId, sender, messageType);
    final mid = base64Encode(opened.mid);
    if (messageId != null || messageKey != null) {
      final visible = await _ledger.claim(
          prefix, 'c$contactUserId', sender, mid,
          id: messageId, messageKey: messageKey ?? '');
      if (!visible) throw const DuplicateMessageException();
    }
    return DecryptedMessage(opened.plaintext, mid: mid);
  }

  /// 信封里对方那把钥的指纹，只用来选会话。
  String _contactFingerprintV3(PrivateEnvelopeV3 envelope) =>
      envelope.senderId == _userId
          ? envelope.recipientFingerprint
          : envelope.senderFingerprint;

  Future<DecryptedMessageV3> _openPrivateV3(
      PrivateEnvelopeV3 envelope,
      ContactSession session,
      int contactUserId,
      int senderUserId,
      int messageType) {
    final mine = senderUserId == _userId;
    final myFingerprint = session.myKey.fingerprint;
    final contactFingerprint = session.contactKey.fingerprint;
    return decryptPrivateV3(
      envelope: envelope,
      sessionKey: session.sessionKey,
      expectedSenderId: senderUserId,
      myUserId: _userId!,
      peerUserId: contactUserId,
      expectedMessageType: messageType,
      expectedSenderFingerprint: mine ? myFingerprint : contactFingerprint,
      expectedRecipientFingerprint: mine ? contactFingerprint : myFingerprint,
    );
  }

  /// 解密旧格式（v1、v2），规则见 [decryptMessage]。
  Future<DecryptedMessage> _decryptLegacy({
    required String encryptedContent,
    required int contactUserId,
    required bool localOnly,
  }) async {
    final message = _LegacyMessage.parse(encryptedContent);
    final myFingerprint = await _getMyKeyFingerprint();
    final hasRecord = contactKeys.hasRecord(contactUserId);

    final String? fingerprint;
    final Uint8List? legacyKey;
    if (message.hasFingerprints) {
      fingerprint = message.contactFingerprint(myFingerprint);
      if (fingerprint == null) {
        // 双方指纹都不是我当前的钥：是发给我以前的钥的，解不开
        throw const E2eeAuthenticationException();
      }
      legacyKey =
          contactKeys.legacySessionByFingerprint(contactUserId, fingerprint);
    } else {
      fingerprint = null;
      legacyKey = contactKeys.legacySession(contactUserId);
    }

    String? tryLegacy() =>
        legacyKey == null ? null : _tryDecrypt(legacyKey, message);

    if (!hasRecord) {
      try {
        if (localOnly) throw StateError('没有联系人公钥记录');
        await contactKeys.recordedSessions(contactUserId);
      } catch (_) {
        final text = tryLegacy();
        if (text == null) rethrow;
        return DecryptedMessage(text, unconfirmedKey: true);
      }
    }

    if (fingerprint != null) {
      final session =
          await contactKeys.findRecordedSession(contactUserId, fingerprint);
      if (session != null) {
        return DecryptedMessage(
            _doDecrypt(session.sessionKey, message.iv, message.ciphertext));
      }
    } else {
      for (final session in await contactKeys.recordedSessions(contactUserId)) {
        final text = _tryDecrypt(session.sessionKey, message);
        if (text != null) return DecryptedMessage(text);
      }
    }

    final text = tryLegacy();
    if (text != null) return DecryptedMessage(text, unconfirmedKey: true);
    throw fingerprint != null
        ? const UnconfirmedKeyException()
        : const E2eeAuthenticationException();
  }

  /// 用户主动查看用未确认的公钥加密的消息：向服务器取回那把公钥来解密。
  /// 结果只用于显示，必须一直标注「密钥未经确认」，不落盘。
  ///
  /// 不登记 v3 的 mid：未确认的钥可能是服务器的，登记了它就能顶掉真消息。
  Future<DecryptedMessage> decryptWithUnconfirmedKey({
    required String encryptedContent,
    required int contactUserId,
    required int senderUserId,
    required int messageType,
  }) async {
    if (isV3(encryptedContent)) {
      final envelope = parsePrivateV3(encryptedContent);
      final session = await contactKeys.fetchUnconfirmedSession(
          contactUserId, _contactFingerprintV3(envelope));
      final opened = await _openPrivateV3(
          envelope, session, contactUserId, senderUserId, messageType);
      return DecryptedMessage(opened.plaintext, unconfirmedKey: true);
    }
    final message = _LegacyMessage.parse(encryptedContent);
    final fingerprint = message.hasFingerprints
        ? message.contactFingerprint(await _getMyKeyFingerprint())
        : null;
    if (fingerprint == null) throw const E2eeAuthenticationException();
    final session = await contactKeys.fetchUnconfirmedSession(
        contactUserId, fingerprint);
    return DecryptedMessage(
      _doDecrypt(session.sessionKey, message.iv, message.ciphertext),
      unconfirmedKey: true,
    );
  }

  String? _tryDecrypt(Uint8List sessionKey, _LegacyMessage message) {
    try {
      return _doDecrypt(sessionKey, message.iv, message.ciphertext);
    } catch (_) {
      return null;
    }
  }

  // ============= 群组密钥加密 =============

  /// 生成随机 AES-256 群组密钥（32 字节）
  Future<Uint8List> generateGroupKey() async {
    ensureIdentityWritable();
    final keyPair = await _x25519.newKeyPair();
    final bytes = await keyPair.extractPrivateKeyBytes();
    return Uint8List.fromList(bytes);
  }

  /// 加密群组密钥（用 ECDH 为指定成员加密）
  /// 返回 Base64 编码的加密密钥
  ///
  /// 只能给用户主动选择的成员调用，见 GroupKeyDistributor。成员公钥有未确认的变更时抛
  /// [IdentityKeyChangedException]；[requireVerified] 时，成员没有验证过就抛
  /// [ContactNotVerifiedException]。
  Future<String> encryptGroupKeyForMember({
    required Uint8List groupKey,
    required int groupId,
    required int keyVersion,
    required int memberUserId,
    bool requireVerified = false,
  }) async {
    ensureIdentityWritable();
    final session = await contactKeys.sessionForSending(memberUserId);
    if (requireVerified && !session.verified) {
      throw const ContactNotVerifiedException();
    }
    return _wrapGroupKey(session, groupKey, groupId, keyVersion, memberUserId);
  }

  /// 群主给自己包群密钥，供自己的其他设备领取。不建立自己的公钥记录。
  Future<String> wrapGroupKeyForSelf({
    required Uint8List groupKey,
    required int groupId,
    required int keyVersion,
  }) async {
    ensureIdentityWritable();
    return _wrapGroupKey(await contactKeys.selfSession(), groupKey, groupId,
        keyVersion, _userId!);
  }

  /// 解开自己包给自己的群密钥，不是自己包的（或内容不合法）返回 null。
  /// 只有持有本机私钥的人才包得出来，所以不看服务器说的分发者是谁。
  Future<Uint8List?> unwrapOwnGroupKey({
    required String encryptedGroupKey,
    required int groupId,
    required int keyVersion,
  }) async {
    final session = await contactKeys.selfSession();
    try {
      return await unwrapGroupKey(encryptedGroupKey, session,
          distributorUserId: _userId!,
          groupId: groupId,
          keyVersion: keyVersion);
    } on E2eeException {
      return null;
    } on FormatException {
      return null;
    }
  }

  Future<String> _wrapGroupKey(ContactSession session, Uint8List groupKey,
      int groupId, int keyVersion, int memberUserId) async {
    if (sendV3) {
      return wrapGroupKeyV3(
        groupKey: groupKey,
        sessionKey: session.sessionKey,
        groupId: groupId,
        keyVersion: keyVersion,
        distributorId: _userId!,
        recipientId: memberUserId,
      );
    }

    final key = encrypt_lib.Key(session.sessionKey);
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
  ///
  /// 只接受分发者已记录的公钥（当前或历史）能解开的包裹。解不开时核对一次分发者的公钥：
  /// 有变更抛 [GroupKeyDistributorChangedException]，等用户确认，不会用新公钥去解；
  /// 没有变更抛 [GroupKeyUnwrapFailedException]。
  /// 只有解开包裹的那把公钥已验证、或本机主动联系过分发者，才自动接受；否则抛
  /// [GroupKeyDistributorUnknownException]，不做首次记录。[confirmedKey] 是用户刚同意
  /// 信任的那把公钥：只用它解，不再询问。
  /// [sendV3] 打开后，版本 1 以外的旧格式包裹抛 [GroupKeyLegacyWrapException]。
  Future<Uint8List> decryptGroupKey({
    required String encryptedGroupKey,
    required int distributorUserId,
    required int groupId,
    required int keyVersion,
    IdentityPublicKey? confirmedKey,
  }) async {
    await loadKeyPair(); // 本机无钥时先报无钥
    if (sendV3 && keyVersion != 1 && !isV3(encryptedGroupKey)) {
      throw const GroupKeyLegacyWrapException();
    }
    if (!contactKeys.hasRecord(distributorUserId)) {
      throw GroupKeyDistributorUnknownException(distributorUserId);
    }
    final sessions = await contactKeys.recordedSessions(distributorUserId);
    for (final session in sessions) {
      if (confirmedKey != null && session.contactKey != confirmedKey) continue;
      final groupKey = await unwrapGroupKey(encryptedGroupKey, session,
          distributorUserId: distributorUserId,
          groupId: groupId,
          keyVersion: keyVersion);
      if (groupKey == null) continue;
      if (confirmedKey == null &&
          !session.verified &&
          !contactKeys.hasContacted(distributorUserId)) {
        throw contactKeys.stateOf(distributorUserId).blocked
            ? GroupKeyDistributorChangedException(distributorUserId)
            : GroupKeyDistributorUnknownException(distributorUserId,
                recordedKey: session.contactKey);
      }
      return groupKey;
    }
    _logger.w('群密钥包裹解不开: distributor=$distributorUserId');
    final ContactKeyState state;
    try {
      state = await contactKeys.refresh(distributorUserId);
    } on ContactKeyUnavailableException {
      throw const GroupKeyUnwrapFailedException(); // 分发者已不在这个群
    }
    throw state.blocked
        ? GroupKeyDistributorChangedException(distributorUserId)
        : const GroupKeyUnwrapFailedException();
  }

  /// 用指定的会话解群密钥包裹，解不开返回 null。
  Future<Uint8List?> unwrapGroupKey(
    String encryptedGroupKey,
    ContactSession session, {
    required int distributorUserId,
    required int groupId,
    required int keyVersion,
  }) async {
    if (isV3(encryptedGroupKey)) {
      try {
        return await unwrapGroupKeyV3(
          content: encryptedGroupKey,
          sessionKey: session.sessionKey,
          groupId: groupId,
          keyVersion: keyVersion,
          distributorId: distributorUserId,
          recipientId: _userId!,
        );
      } on E2eeAuthenticationException {
        return null;
      }
    }
    final text = _tryDecrypt(
        session.sessionKey, _LegacyMessage.parse(encryptedGroupKey));
    if (text == null) return null;
    final groupKey = base64Decode(text);
    if (groupKey.length != 32) {
      throw const E2eeMalformedException('群密钥长度不对');
    }
    return groupKey;
  }

  /// 用本机见过的最高版本群密钥加密群消息。[messageType] 必须与发给服务器的一致。
  /// 密钥与另一个群相同、用户还没处理时抛 [GroupKeyReusedException]。
  Future<String> encryptGroupMessage({
    required String plaintext,
    required int groupId,
    required int messageType,
    Uint8List? mid,
  }) async {
    ensureIdentityWritable();
    ensureNoGroupKeyConflict(groupId);
    final prefix = _keyPrefix;
    final myId = _userId!;
    final groupKey = await currentGroupKey(groupId);
    if (groupKey == null) throw StateError('本机没有这个群的密钥');
    if (sendV3) {
      mid ??= newMessageId();
      await _ledger.registerSent(
          prefix, 'g$groupId', myId, base64Encode(mid));
      return encryptGroupV3(
        plaintext: plaintext,
        groupKey: groupKey.key,
        groupId: groupId,
        senderId: myId,
        messageType: messageType,
        mid: mid,
        keyVersion: groupKey.version,
      );
    }
    final key = encrypt_lib.Key(groupKey.key);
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

  /// 解开一条群消息，不抛异常。发送者、类型、ID 取服务器标明的值，v3 会核对。
  Future<GroupMessageContent> openGroupMessage(GroupMessage message) async {
    try {
      final outer = _groupOuter(message.ciphertext);
      if (outer == null) return const GroupMessageContent(unencrypted: true);
      final prefix = _keyPrefix;
      final keys = _storedGroupKeys(message.groupId);
      final v = outer['v'] ?? 1;

      if (v == 3) {
        final envelope = parseGroupV3(message.ciphertext);
        for (final k in keys.where((k) => k.version == envelope.keyVersion)) {
          final DecryptedMessageV3 opened;
          try {
            opened = await decryptGroupV3(
              envelope: envelope,
              groupKey: base64Decode(k.key),
              groupKeyVersion: k.version,
              expectedGroupId: message.groupId,
              expectedSenderId: message.fromUserId,
              expectedMessageType: message.messageType,
            );
          } on E2eeAuthenticationException {
            continue; // 旧数据里同一版本可能有两把
          }
          final mid = base64Encode(opened.mid);
          final visible = await _ledger.claim(
              prefix, 'g${message.groupId}', message.fromUserId, mid,
              id: serverMessageId(message.id), messageKey: message.messageKey);
          if (!visible) return const GroupMessageContent(duplicate: true);
          return GroupMessageContent(
            text: opened.plaintext,
            mid: mid,
            oldKey: _sentAfterNewerKey(keys, k.version, message.sentAt),
          );
        }
        return const GroupMessageContent();
      }
      if (v != 1) return const GroupMessageContent();

      // 旧格式没有版本号，逐个版本试（最新的优先）
      for (final k in keys.reversed) {
        try {
          return GroupMessageContent(
            text: _doDecrypt(base64Decode(k.key), outer['iv'] as String,
                outer['ciphertext'] as String),
            oldKey: _sentAfterNewerKey(keys, k.version, message.sentAt),
          );
        } catch (_) {
          continue;
        }
      }
    } catch (e) {
      _logger.w('群消息解不开: group=${message.groupId}, id=${message.id}, err=$e');
    }
    return const GroupMessageContent();
  }

  /// 加密群消息的外层（兼容直接 JSON 和 Base64 包裹两种写法）；不是加密格式返回 null。
  static Map<String, dynamic>? _groupOuter(String content) {
    dynamic json;
    try {
      json = jsonDecode(content.trimLeft().startsWith('{')
          ? content
          : utf8.decode(base64Decode(content)));
    } catch (_) {
      return null;
    }
    if (json is! Map<String, dynamic>) return null;
    final encrypted = json['v'] == 3 ||
        (json.containsKey('iv') && json.containsKey('ciphertext'));
    return encrypted ? json : null;
  }

  /// 本机存下更高版本的群密钥之后，还有人用旧版本 [version] 发消息。
  /// 换钥之前的历史消息不算。
  static bool _sentAfterNewerKey(
          List<_StoredGroupKey> keys, int version, DateTime sentAt) =>
      keys.any((k) =>
          k.version > version &&
          !sentAt.isBefore(DateTime.tryParse(k.createdAt ?? '') ?? sentAt));

  /// 保存群密钥到本地 Hive
  ///
  /// 本机已有的（群, 版本）不会被覆盖，要用的密钥在保存后用 [currentGroupKey] 重新读。
  /// 与本机另一个群的密钥相同时不保存，两个群都做标记，抛 [GroupKeyReusedException]。
  Future<void> saveGroupKey(
      int groupId, Uint8List groupKey, int keyVersion) async {
    final box = Hive.box(AppConfig.keysBox);
    final keyBase64 = base64Encode(groupKey);
    final stored = _storedGroupKeys(groupId);

    // 旧数据里同一版本可能有两把（旧代码会改写「当前」），以先记下的为准
    final sameVersion = stored.where((k) => k.version == keyVersion);
    if (sameVersion.isNotEmpty) {
      if (sameVersion.first.key != keyBase64) {
        _logger.w('本机已有这个版本的群密钥，不覆盖: groupId=$groupId, version=$keyVersion');
      }
      return;
    }
    final sameKeyGroups = _otherGroupsWithKey(groupId, keyBase64);
    if (sameKeyGroups.isNotEmpty) {
      await _addKeyConflicts(groupId, sameKeyGroups);
      _logger.e('收到的群密钥与另一个群相同，拒绝: groupId=$groupId, version=$keyVersion');
      throw const GroupKeyReusedException();
    }

    // 保留所有版本，用于解密旧消息
    final keys = [
      ...stored,
      (
        key: keyBase64,
        version: keyVersion,
        createdAt: DateTime.now().toIso8601String(),
      ),
    ];
    Map<String, dynamic> encode(_StoredGroupKey k) =>
        {'key': k.key, 'version': k.version, 'created_at': k.createdAt};
    await box.putAll({
      '${_keyPrefix}group_keys_$groupId':
          jsonEncode([for (final k in keys) encode(k)]),
      '${_keyPrefix}group_key_$groupId': jsonEncode(encode(_highest(keys)!)),
    });
    _logger.i('群密钥已保存: groupId=$groupId, version=$keyVersion');
  }

  /// 本机记下的全部群密钥：版本列表在前，再加上只在「当前」里的（旧数据）。
  List<_StoredGroupKey> _storedGroupKeys(int groupId) {
    final box = Hive.box(AppConfig.keysBox);
    _StoredGroupKey decode(dynamic e) {
      final data = e as Map<String, dynamic>;
      return (
        key: data['key'] as String,
        version: (data['version'] as num?)?.toInt() ?? 0,
        createdAt: data['created_at'] as String?,
      );
    }

    final list = box.get('${_keyPrefix}group_keys_$groupId');
    final current = box.get('${_keyPrefix}group_key_$groupId');
    final keys = [
      if (list != null) ...(jsonDecode(list) as List).map(decode),
    ];
    if (current != null) {
      final key = decode(jsonDecode(current));
      if (!keys.any((k) => k.key == key.key && k.version == key.version)) {
        keys.add(key);
      }
    }
    return keys;
  }

  /// 版本最高的一把；同一版本以先记下的为准。
  static _StoredGroupKey? _highest(List<_StoredGroupKey> keys) {
    _StoredGroupKey? best;
    for (final k in keys) {
      if (best == null || k.version > best.version) best = k;
    }
    return best;
  }

  Set<int> _otherGroupsWithKey(int groupId, String keyBase64) {
    final pattern = RegExp('^${RegExp.escape(_keyPrefix)}group_keys?_(\\d+)\$');
    final otherIds = <int>{
      for (final k in Hive.box(AppConfig.keysBox).keys)
        if (pattern.firstMatch(k.toString()) case final match?)
          int.parse(match.group(1)!),
    }..remove(groupId);
    return otherIds.where((id) {
      try {
        return _storedGroupKeys(id).any((k) => k.key == keyBase64);
      } catch (e) {
        // 别的群数据损坏，不影响这个群
        _logger.w('读取群密钥失败，跳过比较: groupId=$id');
        return false;
      }
    }).toSet();
  }

  // ============= 两个群的密钥相同 =============

  final _keyConflictChanges = StreamController<void>.broadcast();

  /// [groupKeyConflicts] 有变化。
  Stream<void> get groupKeyConflictChanges => _keyConflictChanges.stream;

  String get _keyConflictsKey => '${_keyPrefix}shared_group_keys';

  List<_GroupKeyConflict> _keyConflicts() {
    if (_userId == null || !Hive.isBoxOpen(AppConfig.keysBox)) return const [];
    final raw = Hive.box(AppConfig.keysBox).get(_keyConflictsKey);
    return [
      if (raw != null)
        for (final e in jsonDecode(raw as String) as List)
          (
            later: e['later'] as int,
            earlier: e['earlier'] as int,
            resolved: e['resolved'] as bool,
          ),
    ];
  }

  Future<void> _saveKeyConflicts(List<_GroupKeyConflict> conflicts) async {
    await Hive.box(AppConfig.keysBox).put(
        _keyConflictsKey,
        jsonEncode([
          for (final c in conflicts)
            {'later': c.later, 'earlier': c.earlier, 'resolved': c.resolved},
        ]));
    _keyConflictChanges.add(null);
  }

  /// 已经记过的不再记：用户处理过之后，服务器再重放同一份包裹，不能让先有密钥的群
  /// 又停止发送（后来的群本来就没有密钥）。
  Future<void> _addKeyConflicts(int later, Set<int> earlier) async {
    final conflicts = _keyConflicts();
    final added = [
      for (final id in earlier)
        if (!conflicts.any((c) => c.later == later && c.earlier == id))
          (later: later, earlier: id, resolved: false),
    ];
    if (added.isNotEmpty) await _saveKeyConflicts([...conflicts, ...added]);
  }

  /// 密钥与另一个群相同、用户还没处理的群：停止发送和分发，也不再自动领取。
  Set<int> get groupKeyConflicts => {
        for (final c in _keyConflicts())
          if (!c.resolved) ...[c.later, c.earlier],
      };

  void ensureNoGroupKeyConflict(int groupId) {
    if (groupKeyConflicts.contains(groupId)) {
      throw const GroupKeyReusedException();
    }
  }

  /// 与 [groupId] 有关的一组相同密钥，先找还没处理的：同一个群可能处理过一次，
  /// 又和第三个群冲突。
  ///
  /// [later] 是后收到的群，[earlier] 是先有这把密钥的群。
  ({int later, Set<int> earlier})? groupKeyConflictOf(int groupId) {
    final conflicts = _keyConflicts();
    final open = conflicts.where((c) => !c.resolved);
    final match = open.where((c) => c.later == groupId).firstOrNull ??
        open.where((c) => c.earlier == groupId).firstOrNull ??
        conflicts.where((c) => c.later == groupId).firstOrNull;
    if (match == null) return null;
    final later = match.later;
    return (
      later: later,
      earlier: {
        for (final c in conflicts)
          if (c.later == later) c.earlier,
      },
    );
  }

  /// 用户决定丢弃后来的群 [later] 收到的密钥，之后可以重新领取；先有密钥的群恢复发送。
  ///
  /// 清后来的、不清先有的：先有的那把可能是本机建群时生成的，或已用来读过历史消息，
  /// 清掉就再也读不了；而且清掉之后，同一把钥就能存进后来的群了。
  Future<void> discardLaterGroupKey(int later) async {
    // 被拒的密钥没有保存过。期间从旧手机迁移来的不同密钥是好的，不能清
    if (_storedGroupKeys(later)
        .any((k) => _otherGroupsWithKey(later, k.key).isNotEmpty)) {
      await deleteGroupKey(later);
    }
    final conflicts = _keyConflicts();
    if (!conflicts.any((c) => c.later == later && !c.resolved)) return;
    await _saveKeyConflicts([
      for (final c in conflicts)
        c.later == later
            ? (later: c.later, earlier: c.earlier, resolved: true)
            : c,
    ]);
  }

  /// 发送用的群密钥：本机见过的最高版本，不听服务器降版本。没有返回 null。
  Future<({Uint8List key, int version})?> currentGroupKey(int groupId) async {
    final best = _highest(_storedGroupKeys(groupId));
    return best == null
        ? null
        : (key: base64Decode(best.key), version: best.version);
  }

  /// 获取当前（最新）群密钥，用于加密新消息
  Future<Uint8List?> getGroupKey(int groupId) async =>
      (await currentGroupKey(groupId))?.key;

  /// 获取所有版本的群密钥（用于解密新旧消息）
  Future<List<Uint8List>> getAllGroupKeys(int groupId) async =>
      [for (final k in _storedGroupKeys(groupId)) base64Decode(k.key)];

  /// 获取群密钥版本
  Future<int> getGroupKeyVersion(int groupId) async =>
      (await currentGroupKey(groupId))?.version ?? 0;

  String get _ownGroupPrefix => '${_keyPrefix}gk_owner_';

  final _ownGroupChanges = StreamController<void>.broadcast();

  /// 本机新记下了一个自己的群，要同步给其他设备。
  Stream<void> get ownGroupChanges => _ownGroupChanges.stream;

  /// 这个群是不是自己的。群主不能转让，所以一直有效；记下之后不再听服务器的。
  bool isOwnGroup(int groupId) =>
      Hive.box(AppConfig.keysBox).get('$_ownGroupPrefix$groupId') == true;

  /// 全部记为自己的群。
  Set<int> get ownGroups {
    final prefix = _ownGroupPrefix;
    return {
      for (final key in Hive.box(AppConfig.keysBox).keys)
        if (key is String && key.startsWith(prefix))
          if (int.tryParse(key.substring(prefix.length)) case final id?) id,
    };
  }

  /// 本机建群成功，或服务器说我是群主、而且自包解得开时调用。
  Future<void> markOwnGroup(int groupId) async {
    if (isOwnGroup(groupId)) return;
    await Hive.box(AppConfig.keysBox).put('$_ownGroupPrefix$groupId', true);
    _ownGroupChanges.add(null);
  }

  /// 采用自己的其他设备记下的群。只增不减。
  Future<void> adoptOwnGroups(Set<int> groupIds) =>
      Hive.box(AppConfig.keysBox).putAll({
        for (final id in groupIds)
          if (!isOwnGroup(id)) '$_ownGroupPrefix$id': true,
      });

  /// 删除群密钥（退群时调用）
  Future<void> deleteGroupKey(int groupId) async {
    final box = Hive.box(AppConfig.keysBox);
    await box.delete('${_keyPrefix}group_key_$groupId');
    await box.delete('${_keyPrefix}group_keys_$groupId');
    _logger.i('群密钥已删除: groupId=$groupId');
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

  /// 清除当前用户升级前留下的常规 session key 缓存（不清除指纹缓存）。
  ///
  /// 只在本机身份钥换掉时调用：这份缓存是按旧私钥算的，已经没有意义。
  /// 其他时候不能清：升级后第一次记录联系人公钥时要拿它比对，清掉就等于静默接受新公钥。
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
  /// 不可重入：[action] 内不得再调用本方法或 [generateIdentityKey] 等写入方法，否则死锁。
  Future<T> runWithKeyWriteLock<T>(Future<T> Function() action) {
    final previous = _keyWriteTail;
    final done = Completer<void>();
    _keyWriteTail = done.future;
    return previous.then((_) => action()).whenComplete(done.complete);
  }

  /// 当前初始化的用户 ID（未初始化为 null）
  int? get currentUserId => _userId;

  static const String _localKeyPairSuffix = 'local_keypair';
  static const String _uploadPendingSuffix = 'identity_key_upload_pending';
  static const String _mismatchSuffix = 'identity_mismatch';
  static const String _archivedKeyPairPrefix = 'archived_keypair_';

  /// 本机是否有当前账号的身份钥（只读 Hive，不生成）。
  ///
  /// 服务未初始化时抛 [StateError]：未初始化≠本机无钥，不能据此判断要不要迁移。
  bool hasIdentityKey() {
    if (_storageUserId == null) {
      throw StateError('SignalProtocolService 未初始化');
    }
    return Hive.box(AppConfig.keysBox).get('${_keyPrefix}local_keypair') !=
        null;
  }

  /// 已初始化、本机有身份钥且不是只读：推送跳转、推送 token 上报可以工作。
  /// 只读时不上报：账号已在另一台设备上使用，上报会把那台的推送抢过来。
  bool get isIdentityKeyReady =>
      _userId != null && hasIdentityKey() && !identityReadOnly;

  /// 本机身份公钥的指纹；没有钥返回 null，数据损坏抛异常（不能当成没有钥）。
  String? localIdentityFingerprint() {
    final raw =
        Hive.box(AppConfig.keysBox).get('$_keyPrefix$_localKeyPairSuffix');
    return raw == null ? null : _storedFingerprint(raw);
  }

  /// 本机身份钥的「待上传」信息，没有时为 null。
  PendingIdentityUpload? get pendingIdentityUpload {
    if (_storageUserId == null) {
      throw StateError('SignalProtocolService 未初始化');
    }
    return PendingIdentityUpload.decode(
        Hive.box(AppConfig.keysBox).get('$_keyPrefix$_uploadPendingSuffix'));
  }

  /// 本机身份钥还没确认上传到服务器（需要重传）。
  bool get identityKeyUploadPending => pendingIdentityUpload != null;

  /// 服务器当前的身份钥不是本机这把（在其他设备上重置过）。按账号落盘。
  bool get identityMismatch =>
      _storageUserId != null &&
      Hive.box(AppConfig.keysBox).get('$_keyPrefix$_mismatchSuffix') == true;

  /// [identityMismatch] 的变化通知，供界面显示提示条。
  final ValueNotifier<bool> identityMismatchNotifier = ValueNotifier(false);

  /// 只能看本机历史，不能加密、分发和发起通话：
  /// 身份钥与服务器不一致，或重置还没完成（新钥还不是服务器当前的钥）。
  bool get identityReadOnly =>
      _storageUserId != null &&
      (identityMismatch || (pendingIdentityUpload?.reset ?? false));

  /// 只读时抛 [IdentityReadOnlyException]。加密入口都会调；
  /// 不经过加密、或先有别的副作用的操作（通话、建群、邀请）要自己先调。
  void ensureIdentityWritable() {
    if (identityReadOnly) throw const IdentityReadOnlyException();
  }

  /// 当前用户在 keys / sessions box 里的键前缀（如 "prod_u1_"）
  String get keyStoragePrefix => _keyPrefix;

  /// 公钥指纹：SHA-256 前 8 字节的 hex（与后端 ComputeKeyFingerprint 一致）
  String computeKeyFingerprint(List<int> publicKeyBytes) =>
      _computeFingerprint(publicKeyBytes);

  /// 清除内存中的身份密钥缓存。本机身份密钥及其标记被改写后调用。
  Future<void> invalidateIdentityKeyCaches() async {
    _cachedKeyPair = null;
    contactKeys.clearMemoryCache();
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

  /// 生成新的身份钥并落盘（写入锁内），不上传。
  ///
  /// 只能由登录闸门（IdentityKeyGate，ADR 0002）调用，加解密路径不得生成密钥：
  /// 无条件生成会让换机用户在迁移前就把服务器公钥换掉。
  /// 新钥、[expectedFingerprint]（服务器当前指纹，没有钥时为空串）和 [reset] 一次写入，
  /// 上传和重传都原样使用。本机已有钥（包括损坏的）时抛 [StateError]，绝不覆盖。
  Future<void> generateIdentityKey({
    required int userId,
    required String expectedFingerprint,
    required bool reset,
  }) {
    return _runIdentityWrite(userId, (box, prefix) async {
      if (box.get('$prefix$_localKeyPairSuffix') != null) {
        throw StateError('本机已有身份钥，不能生成新钥覆盖');
      }
      _logger.w('本地无 X25519 密钥对 (user=$userId)，生成新的');
      final keyPair = await _x25519.newKeyPair();
      final privateKeyBytes = await keyPair.extractPrivateKeyBytes();
      final publicKey = await keyPair.extractPublicKey();

      // 钥和「待上传」标记一次写入：写钥后被杀，冷启动也知道要重传。
      // 标记放在前面：万一只写进一半，宁可多重传一次，不能有钥没标记
      await box.putAll({
        '$prefix$_uploadPendingSuffix': PendingIdentityUpload(
          expectedFingerprint: expectedFingerprint,
          reset: reset,
        ).encode(),
        '$prefix$_localKeyPairSuffix': jsonEncode({
          'publicKey': base64Encode(publicKey.bytes),
          'privateKey': base64Encode(privateKeyBytes),
        }),
      });
      _logger.i(
          '已生成新的 X25519 密钥对 (user=$userId, 公钥: ${base64Encode(publicKey.bytes).substring(0, 8)}...)');
    });
  }

  /// 本机已有钥、服务器没有钥：补写「待上传」标记（期望指纹为空串）。
  Future<void> markIdentityUploadPending({
    required int userId,
    required String localFingerprint,
  }) {
    return _runIdentityWrite(userId, (box, prefix) async {
      _requireLocalFingerprint(localFingerprint);
      await box.put('$prefix$_uploadPendingSuffix',
          const PendingIdentityUpload(expectedFingerprint: '').encode());
    });
  }

  /// 服务器当前的钥已确认就是本机这把：清「待上传」和「不一致」标记。
  Future<void> confirmIdentityKeyOnServer({
    required int userId,
    required String localFingerprint,
  }) {
    return _runIdentityWrite(userId, (box, prefix) async {
      _requireLocalFingerprint(localFingerprint);
      await box.deleteAll(
          ['$prefix$_uploadPendingSuffix', '$prefix$_mismatchSuffix']);
    });
  }

  /// 服务器当前的钥不是本机这把：记下来（重启后仍有效），之后不能加密和分发。
  Future<void> markIdentityMismatch({
    required int userId,
    required String localFingerprint,
  }) {
    return _runIdentityWrite(userId, (box, prefix) async {
      _requireLocalFingerprint(localFingerprint);
      await box.put('$prefix$_mismatchSuffix', true);
      // 冲突后不自动重传
      await box.delete('$prefix$_uploadPendingSuffix');
    });
  }

  /// 把本机当前钥改存为 archived_keypair_<指纹>，之后本机没有当前钥。
  /// 归档钥只保留，不用于解密。
  Future<void> archiveIdentityKey({required int userId}) {
    return _runIdentityWrite(userId, (box, prefix) async {
      final raw = box.get('$prefix$_localKeyPairSuffix');
      if (raw == null) throw NoIdentityKeyException(userId: userId);
      final fingerprint = _storedFingerprint(raw);
      // 先写归档再删当前钥：中途被杀最多两份都在，不会丢钥
      await box.put('$prefix$_archivedKeyPairPrefix$fingerprint', raw);
      await box.deleteAll([
        '$prefix$_localKeyPairSuffix',
        '$prefix$_uploadPendingSuffix',
        '$prefix$_mismatchSuffix',
      ]);
    });
  }

  /// 当前账号在本机有没有归档钥。
  bool get hasArchivedIdentityKey {
    final archivePrefix = '$_keyPrefix$_archivedKeyPairPrefix';
    return Hive.box(AppConfig.keysBox)
        .keys
        .any((k) => k.toString().startsWith(archivePrefix));
  }

  /// 本机没有当前钥、且有指纹为 [fingerprint] 的归档钥时恢复它，返回是否恢复。
  ///
  /// 指纹从归档的私钥重新算，不信键名；对不上（数据损坏）就不恢复。
  Future<bool> restoreArchivedIdentityKey({
    required int userId,
    required String fingerprint,
  }) async {
    var restored = false;
    await _runIdentityWrite(userId, (box, prefix) async {
      if (box.get('$prefix$_localKeyPairSuffix') != null) return;
      final raw = box.get('$prefix$_archivedKeyPairPrefix$fingerprint');
      if (raw == null) return;
      try {
        final data = jsonDecode(raw as String) as Map<String, dynamic>;
        final derived = await _x25519
            .newKeyPairFromSeed(base64Decode(data['privateKey'] as String));
        final publicKey = await derived.extractPublicKey();
        if (_computeFingerprint(publicKey.bytes) != fingerprint ||
            _storedFingerprint(raw) != fingerprint) {
          throw const FormatException('归档钥与指纹不符');
        }
      } catch (e) {
        _logger.w('归档身份钥无法使用，不恢复: $e');
        return;
      }
      await box.deleteAll(
          ['$prefix$_uploadPendingSuffix', '$prefix$_mismatchSuffix']);
      await box.put('$prefix$_localKeyPairSuffix', raw);
      restored = true;
    });
    return restored;
  }

  /// 本机没有钥却留着标记（写盘写到一半）：清掉，免得套到之后导入的钥上。
  Future<void> clearIdentityMarksWithoutKey({required int userId}) {
    return _runIdentityWrite(userId, (box, prefix) async {
      if (box.get('$prefix$_localKeyPairSuffix') != null) return;
      await box.deleteAll(
          ['$prefix$_uploadPendingSuffix', '$prefix$_mismatchSuffix']);
    });
  }

  /// 在写入锁内改身份钥及其标记。账号已切换时抛 [IdentityAccountChangedException]，
  /// 什么都不写；[action] 只能用传入的前缀。结束后清缓存、刷新「不一致」通知。
  Future<void> _runIdentityWrite(int userId,
      Future<void> Function(Box box, String prefix) action) {
    return runWithKeyWriteLock(() async {
      if (_userId != userId) throw const IdentityAccountChangedException();
      final box = Hive.box(AppConfig.keysBox);
      final keyPairKey = '$_keyPrefix$_localKeyPairSuffix';
      final before = box.get(keyPairKey);
      await _recordLegacyCacheOwner(box, before);
      try {
        await action(box, _keyPrefix);
      } finally {
        await invalidateIdentityKeyCaches();
        if (box.get(keyPairKey) != before) await _clearUserSessionCache();
        identityMismatchNotifier.value = identityMismatch;
      }
    });
  }

  /// 改动身份钥之前，记下升级前的会话密钥缓存是用哪把钥算的（见
  /// [ContactKeyService.legacyCacheOwnerKey]）。只记一次；没有缓存就不用记。
  /// 本机没有钥或钥已损坏时记空串：不知道是哪把，以后不拿它比对。
  Future<void> _recordLegacyCacheOwner(Box box, dynamic keyPair) async {
    final ownerKey = ContactKeyService.legacyCacheOwnerKey(_keyPrefix);
    if (box.get(ownerKey) != null) return;
    final prefix = _keyPrefix;
    if (!Hive.isBoxOpen(AppConfig.sessionsBox) ||
        !Hive.box(AppConfig.sessionsBox)
            .keys
            .any((k) => k.toString().startsWith(prefix))) {
      return;
    }
    var owner = '';
    if (keyPair != null) {
      try {
        owner = _storedFingerprint(keyPair);
      } catch (_) {}
    }
    await box.put(ownerKey, owner);
  }

  void _requireLocalFingerprint(String expected) {
    if (localIdentityFingerprint() != expected) {
      throw StateError('本机身份钥在核对期间已变化');
    }
  }

  String _storedFingerprint(dynamic raw) {
    final data = jsonDecode(raw as String) as Map<String, dynamic>;
    return _computeFingerprint(base64Decode(data['publicKey'] as String));
  }

  // ============= PreKey 管理 =============

  /// 生成并上传一批 PreKeys（登录闸门按需调用）。
  Future<void> uploadPreKeys({required String deviceId}) =>
      _uploadPreKeys(deviceId);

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

typedef _GroupKeyConflict = ({int later, int earlier, bool resolved});

typedef _StoredGroupKey = ({String key, int version, String? createdAt});

/// 旧格式（v1、v2）私聊消息和群密钥包裹的外层。
class _LegacyMessage {
  final String iv;
  final String ciphertext;
  final bool hasFingerprints;
  final String? senderFingerprint;
  final String? recipientFingerprint;

  _LegacyMessage._(this.iv, this.ciphertext, this.hasFingerprints,
      this.senderFingerprint, this.recipientFingerprint);

  factory _LegacyMessage.parse(String content) {
    if (content.isEmpty) {
      throw ArgumentError('加密内容为空，无法解密');
    }
    final Map<String, dynamic> decoded;
    try {
      decoded = jsonDecode(utf8.decode(base64Decode(content)))
          as Map<String, dynamic>;
    } catch (e) {
      throw const FormatException('加密内容格式无效，Base64/JSON 解析失败');
    }
    final iv = decoded['iv'];
    final ciphertext = decoded['ciphertext'];
    if (iv is! String || ciphertext is! String) {
      throw const FormatException('加密数据缺少必要字段');
    }
    final version = decoded['v'] as int? ?? 1;
    if (version > 2) throw E2eeUnsupportedVersionException(version);
    final sfp = decoded['sfp'];
    final rfp = decoded['rfp'];
    if (version >= 2 && (sfp is! String || rfp is! String)) {
      throw const FormatException('v2 消息缺少指纹字段');
    }
    return _LegacyMessage._(iv, ciphertext, version >= 2,
        sfp is String ? sfp : null, rfp is String ? rfp : null);
  }

  /// 对方的指纹：我的指纹是 sfp 则对方是 rfp，反之亦然。都不是我的返回 null。
  String? contactFingerprint(String mine) => senderFingerprint == mine
      ? recipientFingerprint
      : recipientFingerprint == mine
          ? senderFingerprint
          : null;
}
