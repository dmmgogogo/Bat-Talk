// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 登录闸门和身份公钥上传状态机（ADR 0002，docs/e2ee-hardening-implementation.md 1.1、1.2）。
//
// 只有网络是假的：_FakeServer 按 1.1 的判断表处理上传；生成、落盘、归档、恢复走真实代码。
// 「被杀」用重新 initialize + 冷启动模拟：内存状态清空，只剩盘上的内容。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/device_activation.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/key_service.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

const _envName =
    AppConfig.currentEnvironment == AppEnvironment.production ? 'prod' : 'dev';
const _password = 'correct-horse-7731';

String _prefix(int uid) => '${_envName}_u${uid}_';
String _idKey(int uid) => '${_prefix(uid)}local_keypair';
String _uploadPendingKey(int uid) =>
    '${_prefix(uid)}identity_key_upload_pending';
String _migrationPendingKey(int uid) => '${_prefix(uid)}migration_pending';
String _archivedKey(int uid, String fp) => '${_prefix(uid)}archived_keypair_$fp';

class _Upload {
  _Upload(this.uid, this.fingerprint, this.expected, this.reset, this.password);
  final int uid;
  final String fingerprint;
  final String expected;
  final bool reset;
  final String? password;
}

/// 每个账号当前的指纹，按 1.1 的表判断上传。
class _FakeServer extends IdentityGateNetwork {
  final fingerprints = <int, String?>{};
  final uploads = <_Upload>[];
  final events = <String>[];
  int statusCalls = 0;
  int preKeyUploads = 0;

  int? session;
  String password = _password;
  bool hasPassword = true;
  bool needsPreKeys = false;

  bool statusDown = false;
  bool uploadDown = false; // 请求没到服务器
  bool loseUploadResponse = false; // 服务器处理了，响应丢失
  bool dieBeforeSavingTokens = false;
  bool preKeysDown = false;
  Future<void> Function()? duringStatus;
  Future<void> Function()? duringUpload;
  IdentityUploadTokens? saved;

  /// 当前会话待授权；转正结果由 [activation] 决定
  bool pending = false;
  DeviceActivationResult activation = DeviceActivationResult.activated;
  int activations = 0;
  int servicesStarted = 0;
  Future<void> Function()? duringActivation;

  @override
  bool get sessionPending => pending;

  @override
  Future<DeviceActivationResult> activateDevice() async {
    activations++;
    await duringActivation?.call();
    if (activation == DeviceActivationResult.activated) pending = false;
    return activation;
  }

  @override
  Future<void> verifyInstall() async {}

  /// 升级前的会话：换来的是待授权的
  bool legacy = false;

  @override
  Future<void> upgradeSession() async {
    if (!legacy) return;
    events.add('upgrade');
    legacy = false;
    pending = true;
  }

  @override
  Future<void> startNetworkServices() async => servicesStarted++;

  @override
  int? get sessionUserId => session;

  @override
  Future<IdentityServerStatus> fetchStatus() async {
    statusCalls++;
    final uid = session;
    final fingerprint = fingerprints[uid];
    await duringStatus?.call();
    if (statusDown) throw const SocketException('down');
    return IdentityServerStatus(
        fingerprint: fingerprint, needsPreKeys: needsPreKeys);
  }

  @override
  Future<IdentityUploadTokens?> uploadIdentityKey({
    required List<int> publicKey,
    required String expectedFingerprint,
    required bool reset,
    String? password,
  }) async {
    final uid = session!;
    final fp = SignalProtocolService().computeKeyFingerprint(publicKey);
    uploads.add(_Upload(uid, fp, expectedFingerprint, reset, password));
    events.add('upload');
    if (uploadDown) throw const IdentityKeyUploadException(null, '网络错误');
    if (reset) {
      if (!hasPassword) throw const IdentityKeyUploadException(2701, '');
      if (password == null || password.isEmpty) {
        throw const IdentityKeyUploadException(2704, '');
      }
      if (password != this.password) {
        throw const IdentityKeyUploadException(2702, '');
      }
    }
    final current = fingerprints[uid];
    IdentityUploadTokens? tokens;
    if (current == null) {
      if (expectedFingerprint != '') {
        throw const IdentityKeyUploadException(2304, '');
      }
    } else if (current != fp) {
      if (!reset || expectedFingerprint != current) {
        throw const IdentityKeyUploadException(2304, '');
      }
      tokens = const IdentityUploadTokens(token: 'new', refreshToken: 'newr');
    }
    fingerprints[uid] = fp;
    await duringUpload?.call();
    if (loseUploadResponse) {
      throw const IdentityKeyUploadException(null, '网络错误');
    }
    return tokens;
  }

  @override
  Future<void> uploadPreKeys() async {
    preKeyUploads++;
    events.add('preKeys');
    if (preKeysDown) throw const SocketException('down');
  }

  @override
  Future<void> saveTokens(IdentityUploadTokens tokens) async {
    if (dieBeforeSavingTokens) throw StateError('killed');
    events.add('saveTokens');
    saved = tokens;
    pending = false;
  }
}

void main() {
  final signal = SignalProtocolService();
  late Directory dir;
  late Box keys;
  late Box sessions;
  late Box settings;
  var nextUid = 7000;
  late int uid;
  late _FakeServer server;
  late IdentityKeyGate gate;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('bat_talk_key_gate');
    Hive.init(dir.path);
    keys = await Hive.openBox(AppConfig.keysBox);
    sessions = await Hive.openBox(AppConfig.sessionsBox);
    settings = await Hive.openBox(AppConfig.settingsBox);
  });

  Future<void> loginAs(int userId) async {
    server.session = userId;
    await signal.initialize(
        userId: userId, deviceId: AppConfig.defaultDeviceId);
  }

  setUp(() async {
    await keys.clear();
    await sessions.clear();
    await settings.clear();
    uid = nextUid++;
    server = _FakeServer();
    await loginAs(uid);
    gate = IdentityKeyGate(network: server);
  });

  // 每条用例结束后，盘上（含已被覆盖的旧记录）都不能出现密码
  tearDown(() async {
    for (final box in [keys, sessions, settings]) {
      await box.flush();
    }
    final needle = _password.codeUnits;
    for (final f in dir.listSync().whereType<File>()) {
      final bytes = f.readAsBytesSync();
      expect(_contains(bytes, needle), isFalse, reason: '密码写进了 ${f.path}');
    }
  });

  /// 造一把钥，返回盘上的 JSON 和指纹
  Future<({String json, String fp})> newKey() async {
    final kp = await X25519().newKeyPair();
    final pub = (await kp.extractPublicKey()).bytes;
    return (
      json: jsonEncode({
        'publicKey': base64Encode(pub),
        'privateKey': base64Encode(await kp.extractPrivateKeyBytes()),
      }),
      fp: signal.computeKeyFingerprint(pub)
    );
  }

  Future<String> seedKey() async {
    final k = await newKey();
    await keys.put(_idKey(uid), k.json);
    return k.fp;
  }

  // 让不 await 的后台补 PreKey 跑完
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 5));

  /// 模拟被杀后重启
  Future<KeyGateResult> restart() async {
    await loginAs(uid);
    return IdentityKeyGate(network: server).onColdStart();
  }

  /// 停在询问页、服务器有另一把钥
  Future<String> atPromptWithServerKey() async {
    final other = (await newKey()).fp;
    server.fingerprints[uid] = other;
    expect(await gate.afterAuth(isRegistration: false),
        KeyGateResult.needsMigrationPrompt);
    return other;
  }

  Map<String, dynamic> marker() =>
      jsonDecode(keys.get(_uploadPendingKey(uid)) as String)
          as Map<String, dynamic>;

  group('本机有钥、没有标记：比对指纹', () {
    test('相同：放行，不上传，盘上不变；冷启动、登录、连上 WS 都一样', () async {
      server.fingerprints[uid] = await seedKey();
      final before = keys.toMap();
      expect(await gate.onColdStart(), KeyGateResult.ready);
      expect(await gate.afterAuth(isRegistration: false), KeyGateResult.ready);
      expect(await gate.onConnected(), KeyGateResult.ready);
      await settle();
      expect(server.uploads, isEmpty);
      expect(server.preKeyUploads, 0);
      expect(keys.toMap(), before);
    });

    test('相同且 PreKey 不足：后台补，补失败不影响放行', () async {
      server
        ..fingerprints[uid] = await seedKey()
        ..needsPreKeys = true
        ..preKeysDown = true;
      Object? error;
      expect(await gate.onColdStart(onBackgroundError: (e) => error = e),
          KeyGateResult.ready);
      await settle();
      expect(server.preKeyUploads, 1);
      expect(error, isA<SocketException>());

      // 后端可能一直报「需要补」：每次启动只补一次，不能每次连上都传一批
      await gate.onConnected();
      await settle();
      expect(server.preKeyUploads, 1);
    });

    test('服务器没有钥：上传，期望指纹为空串，不带密码', () async {
      final fp = await seedKey();
      expect(await gate.onColdStart(), KeyGateResult.ready);
      await settle();
      final u = server.uploads.single;
      expect([u.fingerprint, u.expected, u.reset, u.password],
          [fp, '', false, null]);
      expect(server.fingerprints[uid], fp);
      expect(signal.identityKeyUploadPending, isFalse);
      expect(server.preKeyUploads, 1);
    });

    test('不同：不上传，进说明页，结论落盘', () async {
      await seedKey();
      final other = server.fingerprints[uid] = (await newKey()).fp;
      expect(await gate.onColdStart(), KeyGateResult.identityMismatch);
      await settle();
      expect(server.uploads, isEmpty);
      expect(server.fingerprints[uid], other);
      expect(signal.identityMismatch, isTrue);
      expect(signal.identityMismatchNotifier.value, isTrue);
      expect(signal.isIdentityKeyReady, isFalse,
          reason: '不能上报推送 token，会抢走另一台设备的推送');
    });

    test('查不到：放行、不上传、不写标记；联网后首次连上 WS 时查出不一致', () async {
      await seedKey();
      server
        ..fingerprints[uid] = (await newKey()).fp
        ..statusDown = true;
      final before = keys.toMap();
      expect(await gate.onColdStart(), KeyGateResult.ready);
      expect(server.uploads, isEmpty, reason: '查不到不等于服务器没有钥');
      expect(keys.toMap(), before);

      server.statusDown = false;
      expect(await gate.onConnected(), KeyGateResult.identityMismatch);
    });

    test('已知不一致后离线重启：仍是不一致', () async {
      await seedKey();
      server.fingerprints[uid] = (await newKey()).fp;
      await gate.onColdStart();
      server.statusDown = true;
      expect(await restart(), KeyGateResult.identityMismatch);
      expect(signal.identityMismatchNotifier.value, isTrue);
    });

    test('服务器又换回本机这把：清掉不一致', () async {
      final fp = await seedKey();
      server.fingerprints[uid] = (await newKey()).fp;
      await gate.onColdStart();
      server.fingerprints[uid] = fp;
      expect(await gate.onConnected(), KeyGateResult.ready);
      expect(signal.identityMismatch, isFalse);
      expect(signal.identityMismatchNotifier.value, isFalse);
    });

    test('本机钥损坏：放行但不上传、不覆盖', () async {
      await keys.put(_idKey(uid), 'not json {');
      expect(await gate.onColdStart(), KeyGateResult.ready);
      expect(server.uploads, isEmpty);
      expect(keys.get(_idKey(uid)), 'not json {');
    });
  });

  group('注册', () {
    test('生成并上传，期望指纹为空串，返回时钥已就绪', () async {
      expect(await gate.afterAuth(isRegistration: true), KeyGateResult.ready);
      expect(server.uploads.single.expected, '');
      expect(server.uploads.single.reset, isFalse);
      expect(server.fingerprints[uid], signal.localIdentityFingerprint());
      expect(signal.identityKeyUploadPending, isFalse);
      expect(keys.get(_migrationPendingKey(uid)), isNull);
    });

    test('写盘后请求没发出去：放行，标记留着；重启用同一把钥、同一期望指纹重传', () async {
      server.uploadDown = true;
      expect(await gate.afterAuth(isRegistration: true), KeyGateResult.ready);
      final fp = signal.localIdentityFingerprint();
      expect(marker(), {'expected_fingerprint': '', 'reset': false});

      server.uploadDown = false;
      // 先看标记：直接重传，不用先查指纹
      server.statusDown = true;
      expect(await restart(), KeyGateResult.ready);
      expect(server.uploads.last.fingerprint, fp);
      expect(server.uploads.last.expected, '');
      expect(server.statusCalls, 0);
      expect(signal.identityKeyUploadPending, isFalse);
    });

    test('上传成功但响应丢失：重传幂等成功，清标记', () async {
      server.loseUploadResponse = true;
      await gate.afterAuth(isRegistration: true);
      expect(signal.identityKeyUploadPending, isTrue);
      server.loseUploadResponse = false;
      expect(await gate.onConnected(), KeyGateResult.ready);
      expect(signal.identityKeyUploadPending, isFalse);
    });

    test('重传时服务器已有别的钥：按不一致处理，之后不再自动重传', () async {
      server.uploadDown = true;
      await gate.afterAuth(isRegistration: true);
      server.uploadDown = false;
      final other = server.fingerprints[uid] = (await newKey()).fp;
      expect(await gate.onConnected(), KeyGateResult.identityMismatch);
      final count = server.uploads.length;
      expect(await restart(), KeyGateResult.identityMismatch);
      expect(server.uploads.length, count);
      expect(server.fingerprints[uid], other);
    });
  });

  group('旧版本留下的布尔标记', () {
    setUp(() => keys.put(_uploadPendingKey(uid), true));

    test('仍算待上传', () => expect(signal.identityKeyUploadPending, isTrue));

    test('指纹相同：清标记', () async {
      server.fingerprints[uid] = await seedKey();
      expect(await gate.onColdStart(), KeyGateResult.ready);
      expect(server.uploads, isEmpty);
      expect(signal.identityKeyUploadPending, isFalse);
    });

    test('服务器没有钥：按空串上传', () async {
      await seedKey();
      expect(await gate.onColdStart(), KeyGateResult.ready);
      expect(server.uploads.single.expected, '');
      expect(signal.identityKeyUploadPending, isFalse);
    });

    test('服务器是别的钥：不替用户重置，按不一致处理', () async {
      await seedKey();
      server.fingerprints[uid] = (await newKey()).fp;
      expect(await gate.onColdStart(), KeyGateResult.identityMismatch);
      expect(server.uploads, isEmpty);
    });

    test('查不到：放行，标记原样留着', () async {
      await seedKey();
      server.statusDown = true;
      expect(await gate.onColdStart(), KeyGateResult.ready);
      expect(keys.get(_uploadPendingKey(uid)), isTrue);
      expect(server.uploads, isEmpty);
    });
  });

  group('本机无钥', () {
    test('登录、冷启动：停在询问页，不生成、不上传、不联网', () async {
      expect(await gate.afterAuth(isRegistration: false),
          KeyGateResult.needsMigrationPrompt);
      expect(await gate.onColdStart(), KeyGateResult.needsMigrationPrompt);
      expect(gate.migrationPending, isTrue);
      expect(signal.hasIdentityKey(), isFalse);
      expect(server.uploads, isEmpty);
      expect(server.statusCalls, 0);
    });

    test('只剩标记（写盘写到一半）：清掉标记，不会套到之后导入的钥上', () async {
      await keys.put(_uploadPendingKey(uid),
          '{"expected_fingerprint":"aa","reset":true}');
      expect(await gate.onColdStart(), KeyGateResult.needsMigrationPrompt);
      expect(keys.get(_uploadPendingKey(uid)), isNull);
    });

    test('迁移导入完成：没钥抛错；有钥清待迁移标记，冷启动只比对不上传', () async {
      await gate.afterAuth(isRegistration: false);
      await expectLater(gate.completeMigration(), throwsStateError);
      expect(gate.migrationPending, isTrue);
      server.fingerprints[uid] = await seedKey();
      await gate.completeMigration();
      expect(gate.migrationPending, isFalse);
      expect(await gate.onColdStart(), KeyGateResult.ready);
      expect(server.uploads, isEmpty);
    });
  });

  group('询问页点「重置身份」', () {
    test('查不到服务器指纹：抛错，不生成新钥，仍停在询问页', () async {
      await atPromptWithServerKey();
      server.statusDown = true;
      final before = keys.toMap();
      await expectLater(gate.beginReset(),
          throwsA(isA<IdentityServerUnreachableException>()));
      await expectLater(gate.resetIdentity(_password),
          throwsA(isA<IdentityServerUnreachableException>()));
      expect(keys.toMap(), before);
      expect(server.uploads, isEmpty);
    });

    test('服务器没有钥：不是重置，不要密码，直接生成上传', () async {
      await gate.afterAuth(isRegistration: false);
      expect(await gate.beginReset(), KeyGateResult.ready);
      final u = server.uploads.single;
      expect([u.expected, u.reset, u.password], ['', false, null]);
      expect(gate.migrationPending, isFalse);
    });

    test('服务器有钥：要密码，此时还没生成新钥', () async {
      await atPromptWithServerKey();
      expect(await gate.beginReset(), KeyGateResult.needsResetPassword);
      expect(signal.hasIdentityKey(), isFalse);
      expect(server.uploads, isEmpty);
    });
  });

  group('重置身份', () {
    late String oldFp;
    setUp(() async => oldFp = await atPromptWithServerKey());

    test('成功：带期望指纹和密码上传；先存新 token，再补 PreKey，然后才返回', () async {
      expect(await gate.resetIdentity(_password), KeyGateResult.ready);
      final u = server.uploads.single;
      expect([u.expected, u.reset, u.password], [oldFp, true, _password]);
      expect(server.fingerprints[uid], signal.localIdentityFingerprint());
      expect(server.events, ['upload', 'saveTokens', 'preKeys']);
      expect(server.saved!.token, 'new');
      expect(server.saved!.refreshToken, 'newr');
      expect(signal.identityKeyUploadPending, isFalse);
      expect(signal.identityReadOnly, isFalse);
      expect(gate.migrationPending, isFalse);
    });

    test('新钥、期望指纹、重置标志一次写入，标记在前', () async {
      final writes = <String>[];
      final sub = keys.watch().listen((e) {
        if (!e.deleted) writes.add(e.key.toString());
        if (e.key == _idKey(uid)) {
          // 钥出现时标记必须已经完整
          expect(marker(), {'expected_fingerprint': oldFp, 'reset': true});
        }
      });
      server.uploadDown = true;
      await expectLater(gate.resetIdentity(_password),
          throwsA(isA<IdentityKeyUploadException>()));
      await settle();
      await sub.cancel();
      expect(writes, [_uploadPendingKey(uid), _idKey(uid)]);
    });

    test('写盘后被杀：重启要求重新输密码，用同一把钥、同一期望指纹重传', () async {
      server.uploadDown = true;
      await expectLater(gate.resetIdentity(_password),
          throwsA(isA<IdentityKeyUploadException>()));
      final fp = signal.localIdentityFingerprint();
      server.uploadDown = false;

      final count = server.uploads.length;
      expect(await restart(), KeyGateResult.needsResetPassword);
      expect(server.uploads.length, count, reason: '没有密码不能自动重传');
      expect(signal.identityReadOnly, isTrue);
      expect(signal.identityMismatch, isFalse, reason: '有待上传标记，不进说明页');

      expect(await gate.resetIdentity(_password), KeyGateResult.ready);
      expect(server.uploads.last.fingerprint, fp);
      expect(server.uploads.last.expected, oldFp);
      expect(server.fingerprints[uid], fp);
    });

    test('没完成时离线重启：仍停在重置页', () async {
      server.uploadDown = true;
      await expectLater(gate.resetIdentity(_password), throwsException);
      server.statusDown = true;
      expect(await restart(), KeyGateResult.needsResetPassword);
    });

    test('成功但响应丢失：重新登录后指纹相同，清标记恢复，不要密码', () async {
      server.loseUploadResponse = true;
      await expectLater(gate.resetIdentity(_password), throwsException);
      final fp = signal.localIdentityFingerprint();
      expect(server.fingerprints[uid], fp);

      await loginAs(uid);
      expect(await gate.afterAuth(isRegistration: false), KeyGateResult.ready);
      expect(signal.localIdentityFingerprint(), fp);
      expect(signal.identityKeyUploadPending, isFalse);
      expect(signal.identityReadOnly, isFalse);
      expect(server.uploads, hasLength(1));
    });

    test('收到响应、保存新 token 前被杀：标记还在，重新登录后恢复', () async {
      server.dieBeforeSavingTokens = true;
      await expectLater(gate.resetIdentity(_password), throwsStateError);
      expect(signal.identityKeyUploadPending, isTrue,
          reason: '必须先存 token 再清标记');
      expect(await restart(), KeyGateResult.ready);
      expect(signal.identityKeyUploadPending, isFalse);
    });

    test('密码错、没设密码：抛对应错误，不换钥；再试沿用同一把', () async {
      await expectLater(
          gate.resetIdentity('wrong-password'),
          throwsA(isA<IdentityKeyUploadException>().having((e) => e.code,
              'code', IdentityKeyUploadException.codePasswordIncorrect)));
      final fp = signal.localIdentityFingerprint();
      server.hasPassword = false;
      await expectLater(
          gate.resetIdentity(_password),
          throwsA(isA<IdentityKeyUploadException>().having((e) => e.code,
              'code', IdentityKeyUploadException.codePasswordNotSet)));
      server.hasPassword = true;
      expect(await gate.resetIdentity(_password), KeyGateResult.ready);
      expect(server.uploads.map((u) => u.fingerprint).toSet(), {fp});
    });

    test('期间服务器又换了钥：返回冲突，按不一致处理，不重试', () async {
      server.uploadDown = true;
      await expectLater(gate.resetIdentity(_password), throwsException);
      server.uploadDown = false;
      final third = server.fingerprints[uid] = (await newKey()).fp;
      final count = server.uploads.length;
      expect(await gate.resetIdentity(_password),
          KeyGateResult.identityMismatch);
      expect(server.uploads.length, count + 1);
      expect(server.fingerprints[uid], third);
      expect(signal.identityKeyUploadPending, isFalse);
    });

    test('没完成时发现服务器已是第三把钥：直接进说明页，不白要一次密码', () async {
      server.uploadDown = true;
      await expectLater(gate.resetIdentity(_password), throwsException);
      server.fingerprints[uid] = (await newKey()).fp;
      expect(await restart(), KeyGateResult.identityMismatch);
    });

    test('放弃：新钥归档，回到询问页；若其实已生效，下次登录恢复它', () async {
      server.loseUploadResponse = true;
      await expectLater(gate.resetIdentity(_password), throwsException);
      final fp = signal.localIdentityFingerprint()!;
      await gate.abandonReset();
      expect(signal.hasIdentityKey(), isFalse);
      expect(gate.migrationPending, isTrue);
      expect(signal.identityReadOnly, isFalse);

      expect(await gate.afterAuth(isRegistration: false), KeyGateResult.ready);
      expect(signal.localIdentityFingerprint(), fp);
    });

    test('补 PreKey 失败不影响重置结果', () async {
      server.preKeysDown = true;
      expect(await gate.resetIdentity(_password), KeyGateResult.ready);
    });

    test('等响应时退出了登录：不把新 token 写回去', () async {
      server.duringUpload = () async => server.session = null;
      await expectLater(gate.resetIdentity(_password),
          throwsA(isA<IdentityAccountChangedException>()));
      expect(server.saved, isNull);
      expect(signal.identityKeyUploadPending, isTrue);
    });
  });

  group('说明页点「继续」', () {
    late String oldFp;
    late String oldJson;
    setUp(() async {
      oldFp = await seedKey();
      oldJson = keys.get(_idKey(uid)) as String;
      server.fingerprints[uid] = (await newKey()).fp;
      expect(await gate.onColdStart(), KeyGateResult.identityMismatch);
    });

    test('旧钥原样归档，本机不再有当前钥，内存缓存也清掉', () async {
      await signal.loadKeyPair();
      expect(await gate.archiveMismatchedKey(),
          KeyGateResult.needsMigrationPrompt);
      expect(keys.get(_archivedKey(uid, oldFp)), oldJson);
      expect(signal.hasIdentityKey(), isFalse);
      await expectLater(
          signal.loadKeyPair(), throwsA(isA<NoIdentityKeyException>()));
      expect(signal.identityMismatchNotifier.value, isFalse);
      expect(await restart(), KeyGateResult.needsMigrationPrompt);
      expect(server.uploads, isEmpty);
    });

    test('归档后重置身份：新钥与旧钥不同，归档仍在', () async {
      await gate.archiveMismatchedKey();
      expect(await gate.resetIdentity(_password), KeyGateResult.ready);
      expect(signal.localIdentityFingerprint(), isNot(oldFp));
      expect(keys.get(_archivedKey(uid, oldFp)), oldJson);
    });

    test('归档后退出登录再登录：服务器指纹等于归档钥就自动恢复', () async {
      await gate.archiveMismatchedKey();
      server.session = null; // 登出不动 keysBox
      server.fingerprints[uid] = oldFp;
      await loginAs(uid);
      expect(await gate.afterAuth(isRegistration: false), KeyGateResult.ready);
      expect(keys.get(_idKey(uid)), oldJson);
      expect(gate.migrationPending, isFalse);
      expect(server.uploads, isEmpty);
    });

    test('恢复时查不到指纹：不恢复，停在询问页；点重置时再恢复', () async {
      await gate.archiveMismatchedKey();
      server
        ..fingerprints[uid] = oldFp
        ..statusDown = true;
      expect(await restart(), KeyGateResult.needsMigrationPrompt);
      expect(signal.hasIdentityKey(), isFalse);
      server.statusDown = false;
      expect(await gate.beginReset(), KeyGateResult.ready);
      expect(signal.localIdentityFingerprint(), oldFp);
      expect(server.uploads, isEmpty);
    });

    test('归档内容与键名的指纹不符：不恢复', () async {
      await gate.archiveMismatchedKey();
      final wanted = await newKey();
      server.fingerprints[uid] = wanted.fp;
      await keys.put(_archivedKey(uid, wanted.fp), oldJson);
      expect(await restart(), KeyGateResult.needsMigrationPrompt);
      // 公钥对得上、私钥是另一把，同样不恢复
      final mixed = jsonDecode(wanted.json) as Map<String, dynamic>
        ..['privateKey'] = (jsonDecode(oldJson) as Map)['privateKey'];
      await keys.put(_archivedKey(uid, wanted.fp), jsonEncode(mixed));
      expect(await restart(), KeyGateResult.needsMigrationPrompt);
      expect(signal.hasIdentityKey(), isFalse);
    });

    test('停留期间不一致已清除：不归档、不报错，直接放行', () async {
      server.fingerprints[uid] = oldFp;
      await gate.onConnected();
      expect(await gate.archiveMismatchedKey(), KeyGateResult.ready);
      expect(signal.localIdentityFingerprint(), oldFp);
      expect(signal.hasArchivedIdentityKey, isFalse);
    });
  });

  group('会话待授权', () {
    setUp(() => server.pending = true);

    test('有钥且指纹相同：登录、冷启动、收到 2204 都先走挑战，通过才放行', () async {
      server.fingerprints[uid] = await seedKey();
      for (final enter in [
        () => gate.afterAuth(isRegistration: false),
        () => gate.onColdStart(),
        () => gate.onConnected(),
      ]) {
        server
          ..pending = true
          ..activations = 0;
        expect(await enter(), KeyGateResult.ready);
        expect(server.activations, 1);
      }
      expect(server.servicesStarted, 1,
          reason: '只有 2204 那条路径由闸门启动，其他由调用方启动');
    });

    test('升级前的会话：比对指纹之前就换证，对得上才走挑战；对不上、没有钥的不走', () async {
      final fp = await seedKey();
      for (final (fingerprint, result, activations) in [
        (fp, KeyGateResult.ready, 1),
        ('ffffffffffffffff', KeyGateResult.identityMismatch, 0),
      ]) {
        server
          ..fingerprints[uid] = fingerprint
          ..legacy = true
          ..pending = false
          ..activations = 0
          ..duringStatus = () async => expect(server.legacy, isFalse);
        expect(await gate.onColdStart(), result);
        expect(server.activations, activations);
      }
    });

    test('正式会话不走挑战，连上 WS 时也不重复启动网络服务', () async {
      server
        ..pending = false
        ..fingerprints[uid] = await seedKey();
      expect(await gate.onConnected(), KeyGateResult.ready);
      expect([server.activations, server.servicesStarted], [0, 0]);
    });

    test('被拒：进说明页，结论落盘，不启动网络服务', () async {
      server
        ..fingerprints[uid] = await seedKey()
        ..activation = DeviceActivationResult.rejected;
      expect(await gate.onConnected(), KeyGateResult.identityMismatch);
      expect(signal.identityMismatch, isTrue);
      expect(server.servicesStarted, 0);
      expect(gate.localResult(), KeyGateResult.identityMismatch);
    });

    test('没有结论：停在验证页，不记不一致；重启后再试，通过后放行', () async {
      server
        ..fingerprints[uid] = await seedKey()
        ..activation = DeviceActivationResult.unavailable;
      expect(await gate.onColdStart(), KeyGateResult.needsActivation);
      expect(signal.identityMismatch, isFalse);
      expect(gate.localResult(), KeyGateResult.needsActivation,
          reason: '冷启动异常时用它兜底，不能放行');
      expect(await restart(), KeyGateResult.needsActivation);
      server.activation = DeviceActivationResult.activated;
      expect(await restart(), KeyGateResult.ready);
      expect(gate.localResult(), KeyGateResult.ready);
    });

    test('查不到指纹：不因此放行，仍要通过挑战', () async {
      await seedKey();
      server
        ..statusDown = true
        ..activation = DeviceActivationResult.unavailable;
      expect(await gate.onColdStart(), KeyGateResult.needsActivation);
    });

    test('本机无钥、指纹不同：不走挑战', () async {
      server.fingerprints[uid] = (await newKey()).fp;
      expect(await gate.onColdStart(), KeyGateResult.needsMigrationPrompt);
      await seedKey();
      expect(await gate.onColdStart(), KeyGateResult.identityMismatch);
      expect(server.activations, 0);
    });

    test('待授权时不补 PreKey，转正后连上 WS 再补', () async {
      server
        ..fingerprints[uid] = await seedKey()
        ..needsPreKeys = true;
      expect(await gate.onColdStart(), KeyGateResult.ready);
      await settle();
      expect(server.preKeyUploads, 0);
      await gate.onConnected();
      await settle();
      expect(server.preKeyUploads, 1);
    });

    test('出口：迁移或授权导入后走挑战；写入后被杀，重启自动接着走', () async {
      await gate.onColdStart();
      expect(server.activations, 0);
      server
        ..fingerprints[uid] = await seedKey()
        ..activation = DeviceActivationResult.unavailable;
      expect(await gate.completeMigration(), KeyGateResult.needsActivation);
      expect(gate.migrationPending, isFalse);
      server.activation = DeviceActivationResult.rejected;
      expect(await gate.completeMigration(), KeyGateResult.identityMismatch);
      server.activation = DeviceActivationResult.activated;
      expect(await restart(), KeyGateResult.ready);
      expect(server.pending, isFalse);
    });

    test('出口：重置身份直接得到正式会话，不走挑战，用新会话补 PreKey', () async {
      await atPromptWithServerKey();
      expect(await gate.beginReset(), KeyGateResult.needsResetPassword);
      expect(await gate.resetIdentity(_password), KeyGateResult.ready);
      expect(server.events, ['upload', 'saveTokens', 'preKeys']);
      expect([server.activations, server.pending], [0, false]);
    });

    test('重置生效但响应丢失，重新登录仍是待授权：用新钥走挑战', () async {
      await atPromptWithServerKey();
      server.loseUploadResponse = true;
      await expectLater(gate.resetIdentity(_password),
          throwsA(isA<IdentityKeyUploadException>()));
      expect(await restart(), KeyGateResult.ready);
      expect(server.activations, 1);
      expect(signal.identityKeyUploadPending, isFalse);
    });

    test('点重置时恢复了归档钥：走挑战，不直接放行', () async {
      final fp = await seedKey();
      await signal.archiveIdentityKey(userId: uid);
      server
        ..fingerprints[uid] = fp
        ..activation = DeviceActivationResult.unavailable;
      expect(await gate.beginReset(), KeyGateResult.needsActivation);
      expect(signal.localIdentityFingerprint(), fp);
    });

    test('挑战期间换了账号：中止，不给新账号记不一致', () async {
      server
        ..fingerprints[uid] = await seedKey()
        ..activation = DeviceActivationResult.rejected
        ..duringActivation = () => loginAs(uid + 500);
      await expectLater(gate.onColdStart(),
          throwsA(isA<IdentityAccountChangedException>()));
      expect(signal.identityMismatch, isFalse);
      await loginAs(uid);
      expect(signal.identityMismatch, isFalse);
    });
  });

  group('切换账号', () {
    test('另一个账号看不到不一致状态、标记和归档钥，换回来仍在', () async {
      final fp = await seedKey();
      server.fingerprints[uid] = (await newKey()).fp;
      await gate.onColdStart();
      final other = nextUid++;
      await loginAs(other);
      expect(signal.identityReadOnly, isFalse);
      expect(signal.identityMismatchNotifier.value, isFalse);
      expect(await gate.afterAuth(isRegistration: false),
          KeyGateResult.needsMigrationPrompt);

      await loginAs(uid);
      expect(signal.identityMismatchNotifier.value, isTrue);
      await gate.archiveMismatchedKey();
      await loginAs(other);
      expect(signal.hasArchivedIdentityKey, isFalse);
      server.fingerprints[other] = fp;
      expect(await gate.beginReset(), KeyGateResult.needsResetPassword,
          reason: '不能恢复别的账号的归档钥');
    });

    test('查指纹期间切了账号：中止，两个账号都不写、不上传', () async {
      await seedKey();
      final other = nextUid++;
      server.duringStatus = () => loginAs(other);
      final before = keys.toMap();
      await expectLater(gate.onConnected(),
          throwsA(isA<IdentityAccountChangedException>()));
      expect(server.uploads, isEmpty);
      expect(keys.toMap(), before);
    });

    test('加密服务还是旧账号、登录态已是新账号：不上传', () async {
      await seedKey();
      await keys.put(_uploadPendingKey(uid),
          '{"expected_fingerprint":"","reset":false}');
      server.session = nextUid++;
      await expectLater(gate.onColdStart(),
          throwsA(isA<IdentityAccountChangedException>()));
      expect(server.uploads, isEmpty);
    });
  });

  test('重置期间的比对排在后面：不会拿重置前的指纹误判新钥', () async {
    await atPromptWithServerKey();
    final gateOpen = Completer<void>();
    server.duringUpload = () => gateOpen.future;
    final reset = gate.resetIdentity(_password);
    final check = IdentityKeyGate(network: server).onConnected();
    await settle();
    gateOpen.complete();
    expect(await reset, KeyGateResult.ready);
    expect(await check, KeyGateResult.ready);
    expect(signal.identityMismatch, isFalse);
  });

  test('不联网的兜底结论：无钥、不一致、重置没完成都不放行', () async {
    expect(gate.localResult(), KeyGateResult.needsMigrationPrompt);
    await atPromptWithServerKey();
    server.uploadDown = true;
    await expectLater(gate.resetIdentity(_password), throwsException);
    expect(gate.localResult(), KeyGateResult.needsResetPassword);
    server.fingerprints[uid] = (await newKey()).fp;
    await gate.onConnected();
    expect(gate.localResult(), KeyGateResult.identityMismatch);
  });

  group('只读时的拦截', () {
    final groupKey = Uint8List(32);
    Map<String, Future<Object?> Function()> blocked() => {
          '私聊': () =>
              signal.encryptMessage(plaintext: 'hi', recipientUserId: 9),
          '群聊': () =>
              signal.encryptGroupMessage(plaintext: 'hi', groupId: 1, messageType: 1),
          '群密钥分发': () => signal.encryptGroupKeyForMember(
              groupKey: groupKey, groupId: 1, keyVersion: 1, memberUserId: 9),
          '建群': () => signal.generateGroupKey(),
          '通话': () => CallService().makeCall(9),
        };

    Future<void> expectAllBlocked() async {
      for (final e in blocked().entries) {
        await expectLater(
            e.value(), throwsA(isA<IdentityReadOnlyException>()),
            reason: e.key);
      }
      expect(CallService().state, CallState.idle);
    }

    test('不一致：全部拦下，群消息仍能解密看历史', () async {
      final fp = await seedKey();
      await signal.saveGroupKey(1, groupKey, 1);
      final cipher = await signal.encryptGroupMessage(
          plaintext: '历史', groupId: 1, messageType: 1);
      server.fingerprints[uid] = (await newKey()).fp;
      await gate.onColdStart();
      await expectAllBlocked();
      expect(
          (await signal.openGroupMessage(GroupMessage(
            id: 1,
            groupId: 1,
            fromUserId: uid,
            fromUsername: '',
            messageType: 1,
            ciphertext: cipher,
            messageKey: 'k',
            isRecalled: false,
            sentAt: DateTime(2026),
          )))
              .text,
          '历史');

      server.fingerprints[uid] = fp;
      await gate.onConnected();
      await signal.encryptGroupMessage(plaintext: 'ok', groupId: 1, messageType: 1);
    });

    test('重置没完成：同样全部拦下', () async {
      await atPromptWithServerKey();
      server.uploadDown = true;
      await expectLater(gate.resetIdentity(_password), throwsException);
      await expectAllBlocked();
    });

    test('提示按当前语言显示', () async {
      for (final lang in AppLanguage.values) {
        await settings.put('app_language', lang.code);
        expect(const IdentityReadOnlyException().toString(),
            AppText(lang).t('identity_read_only'));
      }
    });
  });
}

bool _contains(List<int> haystack, List<int> needle) {
  outer:
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) continue outer;
    }
    return true;
  }
  return false;
}
