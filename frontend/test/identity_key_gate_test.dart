// 登录闸门（ADR 0002，S4）：本机无钥时登录 / 冷启动先停在询问页，问完才生成。
//
// 上传由测试替身代替：记录调用、按需模拟「生成并落盘」或失败，不连网络。
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

const _envName =
    AppConfig.currentEnvironment == AppEnvironment.production ? 'prod' : 'dev';

String _idKey(int uid) => '${_envName}_u${uid}_local_keypair';
String _uploadPendingKey(int uid) =>
    '${_envName}_u${uid}_identity_key_upload_pending';
String _migrationPendingKey(int uid) => '${_envName}_u${uid}_migration_pending';

/// 上传替身：模拟 initializeKeys 的落盘行为（钥 + 上传标记一次写入，成功后清标记）。
class _FakeUpload {
  _FakeUpload(this.keys, this.uid);
  final Box keys;
  final int uid;
  final calls = <bool>[]; // 每次调用的 allowGenerate
  bool failUpload = false; // 钥落盘了，但上传失败
  bool failGenerate = false; // 连钥都没生成出来

  Future<void> call({required bool allowGenerate}) async {
    calls.add(allowGenerate);
    if (keys.get(_idKey(uid)) == null) {
      if (!allowGenerate) throw const NoIdentityKeyException();
      // 真实生成在 Isolate 里，落盘前至少隔一个事件循环
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (failGenerate) throw StateError('keygen failed');
      await keys.putAll({
        _idKey(uid): jsonEncode({'publicKey': 'AAAA', 'privateKey': 'AAAA'}),
        _uploadPendingKey(uid): true,
      });
    }
    if (failUpload) throw const SocketException('down');
    await keys.delete(_uploadPendingKey(uid));
  }
}

void main() {
  final signal = SignalProtocolService();
  late Box keys;
  var nextUid = 7000;
  late int uid;
  late _FakeUpload upload;
  late IdentityKeyGate gate;

  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('bat_talk_key_gate');
    Hive.init(dir.path);
    keys = await Hive.openBox(AppConfig.keysBox);
    await Hive.openBox(AppConfig.sessionsBox);
  });

  setUp(() async {
    await keys.clear();
    uid = nextUid++;
    await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
    upload = _FakeUpload(keys, uid);
    gate = IdentityKeyGate(uploadKeys: upload.call);
  });

  Future<void> seedKey() => keys.put(
      _idKey(uid), jsonEncode({'publicKey': 'AAAA', 'privateKey': 'AAAA'}));

  // 让 afterAuth 里不 await 的后台上传跑完
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  group('冷启动', () {
    test('老用户本机已有钥：不弹询问、不上传、不写任何标记', () async {
      await seedKey();
      final before = keys.toMap();
      expect(await gate.onColdStart(), KeyGateResult.ready);
      await settle();
      expect(upload.calls, isEmpty, reason: '老用户冷启动不该重新上传');
      expect(keys.toMap(), before);
    });

    test('本机无钥：停在询问页，写待迁移标记，不生成', () async {
      expect(await gate.onColdStart(), KeyGateResult.needsMigrationPrompt);
      await settle();
      expect(upload.calls, isEmpty);
      expect(keys.get(_idKey(uid)), isNull);
      expect(keys.get(_migrationPendingKey(uid)), isTrue);
      expect(gate.migrationPending, isTrue);
    });

    test('有钥且上传未完成：后台重传一次（不允许生成），成功后清标记', () async {
      await seedKey();
      await keys.put(_uploadPendingKey(uid), true);
      expect(await gate.onColdStart(), KeyGateResult.ready);
      await settle();
      expect(upload.calls, [false]);
      expect(keys.get(_uploadPendingKey(uid)), isNull);
    });

    test('有钥 + 待迁移标记（导入后被杀，没有上传标记）：清待迁移标记，不上传', () async {
      await seedKey();
      await keys.put(_migrationPendingKey(uid), true);
      expect(await gate.onColdStart(), KeyGateResult.ready);
      await settle();
      expect(keys.get(_migrationPendingKey(uid)), isNull);
      expect(upload.calls, isEmpty);
    });

    test('有钥 + 待迁移 + 上传标记（选不迁移后被杀）：清待迁移并重传', () async {
      await seedKey();
      await keys.put(_migrationPendingKey(uid), true);
      await keys.put(_uploadPendingKey(uid), true);
      expect(await gate.onColdStart(), KeyGateResult.ready);
      await settle();
      expect(keys.get(_migrationPendingKey(uid)), isNull);
      expect(upload.calls, [false]);
    });
  });

  group('登录 / 注册', () {
    test('登录且本机无钥：停在询问页，不生成、不上传', () async {
      expect(await gate.afterAuth(isRegistration: false),
          KeyGateResult.needsMigrationPrompt);
      await settle();
      expect(upload.calls, isEmpty);
      expect(keys.get(_idKey(uid)), isNull);
      expect(gate.migrationPending, isTrue);
    });

    test('注册且本机无钥：返回前钥已落盘（首页和 WS 开始时钥已就绪）', () async {
      expect(await gate.afterAuth(isRegistration: true), KeyGateResult.ready);
      expect(upload.calls, [true]);
      expect(signal.hasIdentityKey(), isTrue);
      expect(keys.get(_migrationPendingKey(uid)), isNull);
    });

    test('注册时上传失败但钥已落盘：照样放行，上传标记保留', () async {
      upload.failUpload = true;
      expect(await gate.afterAuth(isRegistration: true), KeyGateResult.ready);
      expect(signal.hasIdentityKey(), isTrue);
      expect(signal.identityKeyUploadPending, isTrue);
    });

    test('注册时钥没生成出来：抛错', () async {
      upload.failGenerate = true;
      await expectLater(gate.afterAuth(isRegistration: true), throwsStateError);
      expect(signal.hasIdentityKey(), isFalse);
    });

    test('登录且本机有钥：放行、清待迁移标记、后台照旧重传（不允许生成）', () async {
      await seedKey();
      await keys.put(_migrationPendingKey(uid), true);
      expect(await gate.afterAuth(isRegistration: false), KeyGateResult.ready);
      await settle();
      expect(upload.calls, [false]);
      expect(keys.get(_migrationPendingKey(uid)), isNull);
    });

    test('登录且本机有钥：后台重传失败不影响放行，错误交给回调', () async {
      await seedKey();
      upload.failUpload = true;
      Object? bgError;
      expect(
          await gate.afterAuth(
              isRegistration: false, onBackgroundUploadError: (e) => bgError = e),
          KeyGateResult.ready);
      await settle();
      expect(bgError, isA<SocketException>());
    });
  });

  group('询问页选「不迁移」', () {
    setUp(() async {
      expect(await gate.afterAuth(isRegistration: false),
          KeyGateResult.needsMigrationPrompt);
    });

    test('生成并上传，清待迁移标记', () async {
      await gate.declineMigration();
      expect(upload.calls, [true]);
      expect(signal.hasIdentityKey(), isTrue);
      expect(gate.migrationPending, isFalse);
      expect(signal.identityKeyUploadPending, isFalse);
    });

    test('上传失败但钥已落盘：不抛错，上传标记保留；下次冷启动重传', () async {
      upload.failUpload = true;
      await gate.declineMigration();
      expect(gate.migrationPending, isFalse);
      expect(signal.identityKeyUploadPending, isTrue);

      upload.failUpload = false;
      expect(await gate.onColdStart(), KeyGateResult.ready);
      await settle();
      expect(upload.calls, [true, false]);
      expect(signal.identityKeyUploadPending, isFalse);
    });

    test('钥没生成出来：抛错，待迁移标记保留（重启仍回询问页）', () async {
      upload.failGenerate = true;
      await expectLater(gate.declineMigration(), throwsStateError);
      expect(gate.migrationPending, isTrue);
      expect(await gate.onColdStart(), KeyGateResult.needsMigrationPrompt);
    });
  });

  group('迁移导入完成', () {
    test('本机没有钥：抛错，待迁移标记保留', () async {
      expect(await gate.afterAuth(isRegistration: false),
          KeyGateResult.needsMigrationPrompt);
      await expectLater(gate.completeMigration(), throwsStateError);
      expect(gate.migrationPending, isTrue);
    });

    test('导入后有钥：清待迁移标记，不上传；冷启动按导入的钥直接放行', () async {
      expect(await gate.afterAuth(isRegistration: false),
          KeyGateResult.needsMigrationPrompt);
      await seedKey(); // 模拟导入写入的钥（不带上传标记）
      await gate.completeMigration();
      expect(gate.migrationPending, isFalse);
      expect(await gate.onColdStart(), KeyGateResult.ready);
      await settle();
      expect(upload.calls, isEmpty, reason: '导入的钥不重新上传');
    });
  });
}
