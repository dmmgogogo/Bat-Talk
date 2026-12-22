/// 联系人公钥和会话密钥的唯一入口（docs/e2ee-hardening-implementation.md 1.3）。
///
/// 会话密钥只由本机私钥和**已记录**的公钥算出。加密、解密、群密钥包裹、通话都从这里取，
/// 不直接用服务器返回的公钥，也不用旧的会话密钥缓存。
///
/// - 发送、分发：[sessionForSending]，先向服务器核对公钥，有未确认的变更就抛
///   [IdentityKeyChangedException]。
/// - 接收：[findRecordedSession] / [recordedSessions]，只看本机记录；
///   只有完全没有记录时才联网做首次记录。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';

import '../config/app_config.dart';
import '../utils/debug_log_buffer.dart';
import 'e2ee/e2ee_exceptions.dart';
import 'e2ee/identity_key_record.dart';
import 'key_service.dart';
import 'signal_protocol_service.dart' show IdentityAccountChangedException;

/// 从服务器取公钥（标准 Base64）。返回值不可信。
abstract interface class ContactKeySource {
  /// 联系人当前的身份公钥。
  Future<String> currentIdentityKey(int contactUserId);

  /// 按指纹取公钥（当前或历史）。
  Future<String> identityKeyByFingerprint(
      int contactUserId, String fingerprint);
}

/// 现有后端接口。取密钥包每次会消耗对方一个一次性 PreKey（客户端实际不用它）；
/// 目前没有别的接口能查「对方当前是哪把公钥」。
class ServerContactKeySource implements ContactKeySource {
  const ServerContactKeySource();

  @override
  Future<String> currentIdentityKey(int contactUserId) async {
    final bundle = await KeyService()
        .getPreKeyBundle(contactUserId, deviceId: AppConfig.defaultDeviceId);
    return bundle['identity_key'] as String;
  }

  @override
  Future<String> identityKeyByFingerprint(
          int contactUserId, String fingerprint) =>
      KeyService()
          .getIdentityKeyByFingerprint(contactUserId, fingerprint: fingerprint);
}

/// 与某个联系人的某一把公钥对应的会话。
class ContactSession {
  final IdentityPublicKey contactKey;

  /// 32 字节会话密钥。
  final Uint8List sessionKey;

  /// 算出 [sessionKey] 用的本机公钥。
  final IdentityPublicKey myKey;

  /// [contactKey] 是当前钥、已验证，且没有未确认的变更。
  final bool verified;

  const ContactSession({
    required this.contactKey,
    required this.sessionKey,
    required this.myKey,
    this.verified = false,
  });
}

enum ContactKeyStatus {
  /// 还没有记录。
  unknown,

  unverified,
  verified,

  /// 公钥有未确认的变更，不能加密和分发。
  changed,

  /// 本机记录损坏，不能加密和分发。
  unreadable,
}

/// 给界面用的联系人公钥状态快照。
class ContactKeyState {
  /// 没有记录或记录损坏时为 null。
  final IdentityKeyRecord? record;
  final bool unreadable;

  const ContactKeyState({this.record, this.unreadable = false});

  /// 先看待确认的变更，再看是否已验证：有变更时绝不显示为已验证。
  ContactKeyStatus get status {
    final r = record;
    if (unreadable) return ContactKeyStatus.unreadable;
    if (r == null) return ContactKeyStatus.unknown;
    if (r.pending != null) return ContactKeyStatus.changed;
    return r.verified ? ContactKeyStatus.verified : ContactKeyStatus.unverified;
  }

  /// 不能加密、分发，要用户先处理。
  bool get blocked =>
      status == ContactKeyStatus.changed ||
      status == ContactKeyStatus.unreadable;
}

/// 一次操作开始时的本机账号和密钥。
class _Local {
  final int userId;
  final String prefix;
  final SimpleKeyPair keyPair;
  final IdentityPublicKey publicKey;

  _Local(this.userId, this.prefix, this.keyPair, this.publicKey);
}

class ContactKeyService {
  ContactKeyService({
    required int? Function() currentUserId,
    required String Function() storagePrefix,
    required Future<SimpleKeyPair> Function() loadKeyPair,
    this.source = const ServerContactKeySource(),
  })  : _currentUserId = currentUserId,
        _storagePrefix = storagePrefix,
        _loadKeyPair = loadKeyPair;

  final int? Function() _currentUserId;
  final String Function() _storagePrefix;
  final Future<SimpleKeyPair> Function() _loadKeyPair;

  /// 可替换，供测试注入。
  ContactKeySource source;

  final Logger _logger = createLogger();
  final _x25519 = X25519();
  final _changes = StreamController<int>.broadcast();

  /// 会话密钥的内存缓存，键是双方完整公钥。不落盘。
  final Map<String, Uint8List> _sessionKeys = {};

  /// 正在进行的首次记录，避免同一联系人并发取多个密钥包。
  final Map<String, Future<IdentityKeyRecord>> _firstFetches = {};

  /// 首次记录最近一次失败，键同 [_firstFetches]。只用来限制自动重试。
  final Map<String, ({DateTime at, Object error, StackTrace stack})>
      _fetchFailures = {};

  /// 首次记录失败后，这段时间内不再自动联网。发送和 [refresh] 不受限。
  static const firstFetchRetryInterval = Duration(seconds: 30);

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// 记录的读改写都排在这条链上。
  Future<void> _writeTail = Future.value();

  /// 记录有变化的联系人 ID。
  Stream<int> get changes => _changes.stream;

  /// 切换账号或本机身份钥变化时调用。
  void clearMemoryCache() {
    _sessionKeys.clear();
    _firstFetches.clear();
    _fetchFailures.clear();
  }

  /// 界面测试每条用例一个假时钟，上一条留下的队尾不会再执行，要重新开始。
  @visibleForTesting
  void resetForTest() {
    _writeTail = Future.value();
    clearMemoryCache();
  }

  // ============= 取会话 =============

  /// 发送、包裹群密钥前调用：向服务器核对公钥后返回当前钥的会话。
  ///
  /// 公钥有未确认的变更抛 [IdentityKeyChangedException]；记录损坏、公钥不合法抛
  /// [E2eeMalformedException]（版本不认识时抛 [E2eeUnsupportedVersionException]）；
  /// 网络失败抛底层错误。
  Future<ContactSession> sessionForSending(int contactUserId) async {
    final local = await _local();
    final record = await _refresh(local, contactUserId);
    final key = record.requireUsableKey();
    return _session(local, key, verified: record.verified);
  }

  /// 已确认的当前钥的会话。有记录就不联网，没有记录时做首次记录
  /// （刚失败过就直接抛上次的错误，见 [firstFetchRetryInterval]）。
  /// 有未确认的变更抛 [IdentityKeyChangedException]。
  Future<ContactSession> currentSession(int contactUserId) async {
    final local = await _local();
    final record = await _ensureRecord(local, contactUserId);
    final key = record.requireUsableKey();
    return _session(local, key, verified: record.verified);
  }

  /// 指纹为 [fingerprint] 的已记录公钥（当前或历史）的会话，没有返回 null。
  /// 待确认的公钥不算已记录。完全没有记录时才联网做首次记录。
  Future<ContactSession?> findRecordedSession(
      int contactUserId, String fingerprint) async {
    for (final session in await recordedSessions(contactUserId)) {
      if (session.contactKey.fingerprint == fingerprint) return session;
    }
    return null;
  }

  /// 全部已记录公钥的会话，当前钥在前，历史从新到旧。
  Future<List<ContactSession>> recordedSessions(int contactUserId) async {
    final local = await _local();
    final record = await _ensureRecord(local, contactUserId);
    final current = record.current;
    return [
      if (current != null)
        await _session(local, current,
            verified: record.verified && record.pending == null),
      for (final key in record.history.reversed) await _session(local, key),
    ];
  }

  /// 用户主动查看「使用未确认的密钥加密」的消息时，取回那把公钥。
  ///
  /// 只能用来显示这些消息，并一直标注未经确认：不写入记录，不影响发送和验证状态。
  /// 服务器给的公钥与指纹不符抛 [E2eeMalformedException]。
  Future<ContactSession> fetchUnconfirmedSession(
      int contactUserId, String fingerprint) async {
    final local = await _local();
    final pending = _read(local.prefix, contactUserId)?.pending;
    if (pending != null && pending.fingerprint == fingerprint) {
      return _session(local, pending);
    }
    final key = IdentityPublicKey.fromBase64(
        await source.identityKeyByFingerprint(contactUserId, fingerprint));
    if (key.fingerprint != fingerprint) {
      throw const E2eeMalformedException('公钥与指纹不符');
    }
    return _session(local, key);
  }

  /// 对方还没有记录时，取服务器给的公钥供界面显示。不写入记录，用户确认后再调
  /// [trustFirstKey]。
  Future<ContactSession> previewFirstKey(int contactUserId) async {
    final local = await _local();
    final key = IdentityPublicKey.fromBase64(
        await source.currentIdentityKey(contactUserId));
    return _session(local, key);
  }

  // ============= 记录 =============

  /// 用户同意信任一个人给的群密钥。[shownKey] 是询问时用的那把公钥，不再联网取，
  /// 服务器在询问期间换钥不起作用。还没有记录时用它做首次记录。
  ///
  /// 已有记录、但当前钥和历史钥都不是 [shownKey]，抛 [IdentityKeyMismatchException]；
  /// 有未确认的变更抛 [IdentityKeyChangedException]；
  /// 与升级前的缓存不一致时记为待确认，抛 [IdentityKeyChangedException]。
  Future<void> trustFirstKey(int contactUserId,
      {required IdentityPublicKey shownKey}) async {
    final local = await _local();
    final session = await _session(local, shownKey);
    await _serialized(local, () async {
      final existing = _read(local.prefix, contactUserId);
      if (existing != null) {
        if (existing.requireUsableKey() == shownKey ||
            existing.history.contains(shownKey)) {
          return;
        }
        throw const IdentityKeyMismatchException('公钥记录已经变化');
      }
      final (record, _) = observeIdentityKey(null, shownKey,
          conflictsWithLegacyCache: _conflictsWithLegacyCache(
              local.prefix, contactUserId, session.sessionKey));
      await _write(local, contactUserId, record);
      record.requireUsableKey();
    });
  }

  /// 是否已有记录（损坏的也算有）。
  bool hasRecord(int contactUserId) =>
      _box.get(_recordKey(_storagePrefix(), contactUserId)) != null;

  /// 本机记录的状态，不联网，不抛异常。未登录时按没有记录处理。
  ContactKeyState stateOf(int contactUserId) {
    if (_currentUserId() == null || !Hive.isBoxOpen(AppConfig.keysBox)) {
      return const ContactKeyState();
    }
    try {
      return ContactKeyState(record: _read(_storagePrefix(), contactUserId));
    } on E2eeException {
      return const ContactKeyState(unreadable: true);
    }
  }

  /// 本机身份公钥，安全码用。
  Future<IdentityPublicKey> myPublicKey() async => (await _local()).publicKey;

  /// 向服务器核对公钥并更新记录，返回新状态。公钥有变更时不抛异常，看返回的状态。
  Future<ContactKeyState> refresh(int contactUserId) async {
    final local = await _local();
    return ContactKeyState(record: await _refresh(local, contactUserId));
  }

  /// 用户确认变更。[shownKey] 必须是界面上显示的那把公钥，与待确认的不同就抛
  /// [IdentityKeyMismatchException]，记录不变。
  Future<void> confirmChange(int contactUserId,
          {required IdentityPublicKey shownKey}) =>
      _update(contactUserId,
          (record) => confirmIdentityKeyChange(record, shownKey: shownKey));

  /// 标记已验证。[verifiedKey] 是核对时用的那把公钥，必须是当前钥且没有未确认的变更，
  /// 否则抛 [IdentityKeyMismatchException]。
  Future<void> markVerified(int contactUserId,
          {required IdentityPublicKey verifiedKey}) =>
      _update(
          contactUserId,
          (record) =>
              markIdentityKeyVerified(record, verifiedKey: verifiedKey));

  /// 用户看过「曾出现过变更」的提示后清除它，不影响验证状态。[shownKey] 是界面上
  /// 显示的那把公钥；不是已验证、有未确认的变更或钥对不上时抛
  /// [IdentityKeyMismatchException]，记录不变。
  Future<void> dismissChangeSeen(int contactUserId,
          {required IdentityPublicKey shownKey}) =>
      _update(contactUserId, (record) {
        if (!record.verified ||
            record.pending != null ||
            record.current != shownKey) {
          throw const IdentityKeyMismatchException('公钥记录已经变化');
        }
        final json = jsonDecode(record.toJson()) as Map<String, dynamic>;
        return IdentityKeyRecord.fromJson(
            jsonEncode({...json, 'change_seen': false}));
      });

  // ============= 主动联系过 =============

  /// 本机主动给这个人发过消息、邀请过他或给他分发过群密钥。
  /// 只由本机操作写入：收到他的消息、服务器说有过会话都不算。
  bool hasContacted(int contactUserId) =>
      _box.get(_contactedKey(_storagePrefix(), contactUserId)) == true;

  /// 用户主动操作成功后调用。[asUserId] 是操作开始时的账号，期间切换了账号就不写。
  /// 写失败只记日志：操作本身已经成功，最多以后多问一次。
  Future<void> markContacted(Iterable<int> contactUserIds,
      {required int? asUserId}) async {
    if (asUserId == null || _currentUserId() != asUserId) return;
    try {
      final prefix = _storagePrefix();
      await _box.putAll({
        for (final id in contactUserIds)
          if (id != asUserId) _contactedKey(prefix, id): true,
      });
    } catch (e) {
      _logger.w('记录主动联系过失败: $e');
    }
  }

  static String _contactedKey(String prefix, int contactUserId) =>
      '${prefix}contacted_$contactUserId';

  /// 记录损坏时，由用户主动重建：服务器当前的公钥进「待确认」，仍要用户再确认一次。
  /// 记录没有损坏时什么都不做。
  Future<void> rebuildUnreadableRecord(int contactUserId) async {
    final local = await _local();
    final seen = IdentityPublicKey.fromBase64(
        await source.currentIdentityKey(contactUserId));
    await _session(local, seen); // 不可用的公钥不写入
    await _serialized(local, () async {
      try {
        _read(local.prefix, contactUserId);
        return;
      } on E2eeException {
        final (record, _) =
            observeIdentityKey(null, seen, conflictsWithLegacyCache: true);
        await _write(local, contactUserId, record);
      }
    });
  }

  // ============= 升级前的会话密钥缓存（只读，只给 v1、v2 消息用） =============

  /// 按指纹缓存的会话密钥。
  Uint8List? legacySessionByFingerprint(
      int contactUserId, String fingerprint) {
    final raw = Hive.box(AppConfig.sessionsBox).get(
        '${_storagePrefix()}fp_${contactUserId}_${AppConfig.defaultDeviceId}_$fingerprint');
    return raw == null ? null : _parseLegacySession(raw);
  }

  /// 没有指纹的会话密钥缓存。
  Uint8List? legacySession(int contactUserId) {
    final raw = _legacyRaw(_storagePrefix(), contactUserId);
    return raw == null ? null : _parseLegacySession(raw);
  }

  dynamic _legacyRaw(String prefix, int contactUserId) =>
      Hive.box(AppConfig.sessionsBox)
          .get('$prefix${contactUserId}_${AppConfig.defaultDeviceId}');

  List<dynamic> _legacyFingerprintRaws(String prefix, int contactUserId) {
    final box = Hive.box(AppConfig.sessionsBox);
    final start = '${prefix}fp_${contactUserId}_${AppConfig.defaultDeviceId}_';
    return [
      for (final key in box.keys)
        if (key is String && key.startsWith(start)) box.get(key),
    ];
  }

  static Uint8List? _parseLegacySession(dynamic raw) {
    try {
      final key = base64Decode(
          (jsonDecode(raw as String) as Map)['sessionKey'] as String);
      return key.length == 32 ? key : null;
    } catch (_) {
      return null;
    }
  }

  // ============= 内部 =============

  Box get _box => Hive.box(AppConfig.keysBox);

  static String _recordKey(String prefix, int contactUserId) =>
      '${prefix}contact_identity_$contactUserId';

  Future<_Local> _local() async {
    final userId = _currentUserId();
    if (userId == null) throw StateError('SignalProtocolService 未初始化');
    final prefix = _storagePrefix();
    final keyPair = await _loadKeyPair();
    final publicKey = IdentityPublicKey(
        Uint8List.fromList((await keyPair.extractPublicKey()).bytes));
    _requireSameAccount(userId);
    return _Local(userId, prefix, keyPair, publicKey);
  }

  void _requireSameAccount(int userId) {
    if (_currentUserId() != userId) {
      throw const IdentityAccountChangedException();
    }
  }

  Future<IdentityKeyRecord> _ensureRecord(_Local local, int contactUserId) {
    final record = _read(local.prefix, contactUserId);
    if (record != null) return Future.value(record);
    final key = '${local.prefix}$contactUserId';
    final failure = _fetchFailures[key];
    if (failure != null) {
      final age = now().difference(failure.at);
      // 系统时间被调回去时不能一直拦着
      if (!age.isNegative && age < firstFetchRetryInterval) {
        return Future.error(failure.error, failure.stack);
      }
      _fetchFailures.remove(key);
    }
    return _firstFetches[key] ??=
        _firstFetch(local, contactUserId, key).whenComplete(() {
      // 不能写成箭头函数：remove 返回的就是这个 Future，会变成自己等自己
      _firstFetches.remove(key);
    });
  }

  Future<IdentityKeyRecord> _firstFetch(
      _Local local, int contactUserId, String key) async {
    try {
      return await _refresh(local, contactUserId);
    } catch (e, stack) {
      if (_currentUserId() == local.userId &&
          _box.get(_recordKey(local.prefix, contactUserId)) == null) {
        _fetchFailures[key] = (at: now(), error: e, stack: stack);
      }
      rethrow;
    }
  }

  /// 取服务器当前的公钥，更新记录。变更已落盘后才返回。
  Future<IdentityKeyRecord> _refresh(_Local local, int contactUserId) async {
    final seen = IdentityPublicKey.fromBase64(
        await source.currentIdentityKey(contactUserId));
    // 先算会话密钥：全零的公钥在这里被拒绝，不会进记录
    final session = await _session(local, seen);
    return _serialized(local, () async {
      final existing = _read(local.prefix, contactUserId);
      final (record, result) = observeIdentityKey(
        existing,
        seen,
        conflictsWithLegacyCache: existing == null &&
            _conflictsWithLegacyCache(
                local.prefix, contactUserId, session.sessionKey),
      );
      if (result == IdentityKeyObservation.changed) {
        _logger.w('联系人公钥有变更，等待确认: contact=$contactUserId');
      }
      // 内容没变就不写，也不发通知，否则监听方会反复刷新
      if (record.toJson() != existing?.toJson()) {
        await _write(local, contactUserId, record);
      }
      return record;
    });
  }

  /// 升级后第一次记录：旧缓存存在、但与服务器给的公钥算出的不一致（读不出来也算）。
  ///
  /// 没有指纹的缓存是最后一次使用的钥，有它就只认它：退回更早的钥也算变更。
  /// 旧版每次登录都会清掉它，这时改看按指纹的缓存。里面可能有对方的历史公钥，
  /// 旧数据分不出哪把是最新的，所以对上任意一把就算以前见过，全对不上才算变更。
  bool _conflictsWithLegacyCache(
      String prefix, int contactUserId, Uint8List sessionKey) {
    final latest = _legacyRaw(prefix, contactUserId);
    final cached = latest != null
        ? [latest]
        : _legacyFingerprintRaws(prefix, contactUserId);
    if (cached.isEmpty) return false;
    final expected = base64Encode(sessionKey);
    return !cached.any((raw) {
      final key = _parseLegacySession(raw);
      return key != null && base64Encode(key) == expected;
    });
  }

  Future<void> _update(int contactUserId,
      IdentityKeyRecord Function(IdentityKeyRecord record) change) async {
    final local = await _local();
    await _serialized(local, () async {
      final record = _read(local.prefix, contactUserId);
      if (record == null) {
        throw const IdentityKeyMismatchException('还没有公钥记录');
      }
      await _write(local, contactUserId, change(record));
    });
  }

  /// 没有返回 null；有但读不出来抛 [E2eeException]，不能当成第一次见到。
  IdentityKeyRecord? _read(String prefix, int contactUserId) {
    final raw = _box.get(_recordKey(prefix, contactUserId));
    if (raw == null) return null;
    if (raw is! String) throw const E2eeMalformedException('公钥记录类型不对');
    return IdentityKeyRecord.fromJson(raw);
  }

  Future<void> _write(
      _Local local, int contactUserId, IdentityKeyRecord record) async {
    await _box.put(_recordKey(local.prefix, contactUserId), record.toJson());
    _changes.add(contactUserId);
  }

  Future<T> _serialized<T>(_Local local, Future<T> Function() action) {
    final previous = _writeTail;
    final done = Completer<void>();
    _writeTail = done.future;
    return previous.then((_) {
      _requireSameAccount(local.userId);
      return action();
    }).whenComplete(done.complete);
  }

  Future<ContactSession> _session(_Local local, IdentityPublicKey key,
      {bool verified = false}) async {
    final cacheKey = '${local.publicKey.base64}|${key.base64}';
    final sessionKey =
        _sessionKeys[cacheKey] ??= await _deriveSessionKey(local.keyPair, key);
    return ContactSession(
      contactKey: key,
      sessionKey: sessionKey,
      myKey: local.publicKey,
      verified: verified,
    );
  }

  /// X25519 后经 HKDF-SHA256 派生 32 字节会话密钥，双方算出的相同。
  Future<Uint8List> _deriveSessionKey(
      SimpleKeyPair mine, IdentityPublicKey theirs) async {
    final shared = await _x25519.sharedSecretKey(
      keyPair: mine,
      remotePublicKey: SimplePublicKey(theirs.bytes, type: KeyPairType.x25519),
    );
    final sharedBytes = await shared.extractBytes();
    if (sharedBytes.every((b) => b == 0)) {
      throw const E2eeMalformedException('对方公钥不可用');
    }
    final derived = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(sharedBytes),
      nonce: const <int>[],
      info: utf8.encode('SecureChat-SessionKey-v1'),
    );
    return Uint8List.fromList(await derived.extractBytes());
  }
}
