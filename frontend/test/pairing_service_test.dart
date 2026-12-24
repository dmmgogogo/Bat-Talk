// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 扫码授权两端的流程（多端规格 6.4 到 6.6）：用假服务器完整走一遍、服务器篡改、各中断点。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/key_migration/key_migration_service.dart';
import 'package:bat_talk/services/pairing/pairing_api.dart';
import 'package:bat_talk/services/pairing/pairing_codec.dart';
import 'package:bat_talk/services/pairing/pairing_local.dart';
import 'package:bat_talk/services/pairing/pairing_receiver.dart';
import 'package:bat_talk/services/pairing/pairing_sender.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/utils/debug_log_buffer.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';
import 'pairing_test_helpers.dart';

void main() {
  final signal = SignalProtocolService();
  late Box keys, user;
  late DateTime clock;
  late FakePairingServer server;
  late FakePairingLocal oldLocal, newLocal;
  late PairingReceiver receiver;
  late PairingSender sender;
  late Person me, bob;
  late PairingPayload exported;
  var uid = 9100;

  final group1 = Uint8List(32)..fillRange(0, 32, 11);
  final group2 = Uint8List(32)..fillRange(0, 32, 12);

  String groupKeyJson(int version, Uint8List key) => jsonEncode(
      {'key': base64Encode(key), 'version': version, 'created_at': 'x'});

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('pairing')).path);
    keys = await openMemoryBox(AppConfig.keysBox);
    user = await openMemoryBox(AppConfig.userBox);
    await openMemoryBox(AppConfig.sessionsBox);
    await openMemoryBox(AppConfig.settingsBox);
  });

  PairingPayload copy(PairingPayload p) =>
      PairingPayload.decode(Uint8List.fromList(p.encode()));

  setUp(() async {
    uid++;
    clock = DateTime(2026, 12, 22, 12);
    DebugLogBuffer.instance.clear();
    await keys.clear();
    await user.putAll({'token': 't', 'user_id': uid, 'auth_state': 'full'});
    me = await Person.create();
    bob = await Person.create();
    final p = prefixOf(uid);
    await keys.putAll({
      '${p}local_keypair': await me.storedJson(),
      '${p}group_keys_7':
          '[${groupKeyJson(1, group1)},${groupKeyJson(2, group2)}]',
      '${p}group_key_7': groupKeyJson(2, group2),
      '${p}gk_owner_7': true,
      '${p}ikr_seen_${me.fp}': 5,
      '${p}ikr_hash_${me.fp}': 'ab' * 32,
    });
    signal.contactKeys
      ..resetForTest()
      ..source = (FakeKeySource()..current[900] = bob.key.base64);
    await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
    await signal.contactKeys.refresh(900);
    // 两台设备是同一个账号，而测试里只有一份存储：先导出，再清空当作新设备
    exported = await const PairingLocal().exportPayload();
    await keys.clear();
    await signal.invalidateIdentityKeyCaches();

    server = FakePairingServer(() => clock);
    oldLocal = FakePairingLocal(uid: uid, payload: () => copy(exported));
    newLocal = FakePairingLocal(
        uid: uid, fingerprint: me.fp, real: const PairingLocal());
    receiver = PairingReceiver(
        api: server,
        local: newLocal,
        now: () => clock,
        pollInterval: const Duration(milliseconds: 1));
    sender = PairingSender(
        api: server,
        local: oldLocal,
        now: () => clock,
        pollInterval: const Duration(milliseconds: 1));
  });

  // 停掉还在轮询的，免得串到下一条用例
  tearDown(() async {
    for (final end in [receiver.dispose, sender.dispose]) {
      try {
        end();
      } on FlutterError {
        // 用例里已经离开过页面
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  });

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 2000 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(done(), isTrue,
        reason: '停在 N=${receiver.stage} ${receiver.errorKey}'
            ' O=${sender.stage} ${sender.errorKey}');
  }

  Future<void> receiverAt(PairingReceiverStage stage) =>
      until(() => receiver.stage == stage);
  Future<void> senderAt(PairingSenderStage stage) =>
      until(() => sender.stage == stage);
  Future<void> receiverFails(String key) async {
    await receiverAt(PairingReceiverStage.failed);
    expect(receiver.errorKey, key);
    expect(keys.isEmpty, isTrue, reason: '本机不能有任何写入');
    expect(receiver.qr, isNull);
  }

  Future<void> scan() async {
    unawaited(receiver.start());
    await receiverAt(PairingReceiverStage.showingCode);
    await sender.onScanned(receiver.qr!);
    await senderAt(PairingSenderStage.confirm);
  }

  Future<void> toCode() async {
    await scan();
    unawaited(sender.authorize());
    await senderAt(PairingSenderStage.showingCode);
    await receiverAt(PairingReceiverStage.enterCode);
  }

  String wrong(String code) => code == '000000' ? '000001' : '000000';

  test('两端完整走一遍：身份钥、全部群密钥、公钥记录都写入，两端都显示成功', () async {
    server.deviceName = '\u202e我的\n手机';
    await toCode();
    expect(sender.peerName, '我的手机');
    expect(sender.peerType, 'iOS');
    expect(keys.isEmpty, isTrue, reason: '输入短码之前不能写入');
    final code = sender.shortCode!;
    await receiver.submitCode(code);
    expect(receiver.stage, PairingReceiverStage.imported);
    await senderAt(PairingSenderStage.done);
    expect(sender.shortCode, isNull);

    final p = prefixOf(uid);
    expect(signal.localIdentityFingerprint(), me.fp);
    expect(
        [
          for (final g in KeyMigrationService().exportAllGroupKeys())
            for (final v in g.versions) (g.groupId, v.version, v.key.first)
        ],
        [(7, 1, 11), (7, 2, 12)]);
    expect(jsonDecode(keys.get('${p}group_key_7') as String)['version'], 2);
    expect(signal.contactKeys.hasRecord(900), isTrue);
    expect(signal.ownGroups, {7});
    expect(keys.get('${p}ikr_seen_${me.fp}'), 5);
    expect(keys.get('${p}ikr_hash_${me.fp}'), 'ab' * 32);

    final log = DebugLogBuffer.instance.export();
    for (final secret in [
      code,
      server.lastId,
      base64Encode(exported.privateKey),
      base64Encode(group1),
      kPairingQrPrefix,
    ]) {
      expect(log, isNot(contains(secret)));
    }
  });

  test('短码输错：会话作废，没有写入，再输对的也没用', () async {
    await toCode();
    final code = sender.shortCode!;
    expect(await receiver.submitCode('12345'), isFalse, reason: '格式不对不算');
    expect(receiver.stage, PairingReceiverStage.enterCode);
    await receiver.submitCode(wrong(code));
    await receiverFails('md_pair_code_wrong');
    await receiver.submitCode(code);
    await receiverFails('md_pair_code_wrong');
    expect(newLocal.imports, 0);
    await until(() => server.sessions.isEmpty);
    await senderAt(PairingSenderStage.unconfirmed);
  });

  group('恶意服务器', () {
    Future<void> deliver(
        Map<String, dynamic> Function(Map<String, dynamic>) change) async {
      server.tamper = (call, reply) =>
          call == 'get' && reply['status'] == 'delivered'
              ? change(reply)
              : reply;
      await scan();
      unawaited(sender.authorize());
    }

    Future<void> rejected(String key) async {
      await receiverFails(key);
      expect(server.calls, isNot(contains('received')),
          reason: '没有通过核对不能交出随机数');
    }

    test('替换 eph_pub_o', () async {
      final other = await Person.create();
      await deliver((r) => {...r, 'eph_pub_o': other.key.base64});
      await rejected('md_pair_decrypt_failed');
    });
    test('eph_pub_o 是低阶点或格式不对', () async {
      await deliver((r) => {...r, 'eph_pub_o': base64Encode(Uint8List(32))});
      await rejected('md_pair_decrypt_failed');
    });
    test('改密文一个比特', () async {
      await deliver((r) {
        final ct = base64Decode(r['ciphertext'] as String)..[60] ^= 1;
        return {...r, 'ciphertext': base64Encode(ct)};
      });
      await rejected('md_pair_decrypt_failed');
    });
    test('缺字段、类型不对', () async {
      await deliver((r) => {'status': 'delivered', 'eph_pub_o': 5});
      await rejected('md_pair_decrypt_failed');
    });
    test('没交出随机数就说已完成', () async {
      server.tamper = (call, reply) =>
          call == 'get' ? {...reply, 'status': 'done'} : reply;
      unawaited(receiver.start());
      await rejected('md_pair_failed');
    });
    test('谎报指纹：两端握手记录不同，解密失败', () async {
      newLocal.fingerprint = bob.fp;
      await deliver((r) => r);
      await rejected('md_pair_decrypt_failed');
    });
    test('服务器没有身份钥', () async {
      newLocal.fingerprint = null;
      await deliver((r) => r);
      await rejected('md_pair_mismatch');
    });
    test('会话号不合法', () async {
      server.tamper = (call, reply) =>
          call == 'create' ? {'pairing_id': '../x'} : reply;
      unawaited(receiver.start());
      await receiverFails('md_pair_failed');
    });
    test('换掉随机数：旧设备显示的短码对不上', () async {
      server.tamper = (call, reply) =>
          call == 'peer' && reply['nonce'] != ''
              ? {...reply, 'nonce': base64Encode(Uint8List(16))}
              : reply;
      await toCode();
      await receiver.submitCode(sender.shortCode!);
      await receiverFails('md_pair_code_wrong');
    });
    test('旧设备只认第一次拿到的随机数', () async {
      await toCode();
      final code = sender.shortCode;
      server.tamper = (call, reply) => call == 'peer'
          ? {...reply, 'nonce': base64Encode(Uint8List(16))}
          : reply;
      final polls = server.calls.length;
      await until(() => server.calls.length > polls + 4);
      expect(sender.shortCode, code);
    });
    test('伪造完成确认：旧设备不显示成功', () async {
      await toCode();
      server.tamper = (call, reply) => call == 'peer'
          ? {
              ...reply,
              'status': 'done',
              'confirm': base64Encode(Uint8List(32))
            }
          : reply;
      await senderAt(PairingSenderStage.unconfirmed);
    });
    test('只改状态为 done、没有确认值：不显示成功', () async {
      await toCode();
      server.tamper = (call, reply) =>
          call == 'peer' ? {...reply, 'status': 'done'} : reply;
      final polls = server.calls.length;
      await until(() => server.calls.length > polls + 4);
      expect(sender.stage, PairingSenderStage.showingCode);
    });
  });

  group('载荷与账号不符时不写入', () {
    PairingPayload change({int? userId, Uint8List? priv, Uint8List? pub}) {
      final p = copy(exported);
      return PairingPayload(
          userId: userId ?? p.userId,
          privateKey: priv ?? p.privateKey,
          publicKey: pub ?? p.publicKey,
          groups: p.groups,
          records: p.records);
    }

    Future<void> send(PairingPayload Function() payload) async {
      oldLocal.payload = payload;
      await scan();
      unawaited(sender.authorize());
    }

    test('账号', () async {
      await send(() => change(userId: uid + 1));
      await receiverFails('md_pair_mismatch');
    });
    test('私钥和公钥不配', () async {
      final priv =
          Uint8List.fromList(await bob.pair.extractPrivateKeyBytes());
      await send(() => change(priv: priv));
      await receiverFails('md_pair_mismatch');
    });
    test('指纹不是服务器当前的', () async {
      final priv =
          Uint8List.fromList(await bob.pair.extractPrivateKeyBytes());
      await send(() => change(priv: priv, pub: bob.key.bytes));
      // 指纹在握手记录里，两边不同时先在解密这一步失败
      await receiverFails('md_pair_decrypt_failed');
    });
    test('握手记录按服务器指纹算、载荷里却是另一把钥：能解密也不接受', () async {
      final priv =
          Uint8List.fromList(await bob.pair.extractPrivateKeyBytes());
      final forged = change(priv: priv, pub: bob.key.bytes);
      unawaited(receiver.start());
      await receiverAt(PairingReceiverStage.showingCode);
      final qr = PairingQr.decode(receiver.qr!);
      final ephemeral = Uint8List(32)..fillRange(0, 32, 9);
      final ephemeralPub = await x25519PublicKey(ephemeral);
      final attacker = await PairingKeys.derive(
        privateKey: ephemeral,
        remotePublicKey: qr.ephemeralPublicKey,
        secret: qr.secret,
        transcript: pairingTranscript(
          userId: uid,
          pairingId: qr.pairingId,
          newDevicePublicKey: qr.ephemeralPublicKey,
          oldDevicePublicKey: ephemeralPub,
          identityFingerprint: me.fp,
        ),
      );
      await server.submitPayload(qr.pairingId, ephemeralPub,
          await attacker.seal(forged.encode()));
      await receiverFails('md_pair_mismatch');
      expect(server.calls, isNot(contains('received')));
    });
    test('公钥记录格式不对', () async {
      await send(() => copy(exported)..records['ikr_version'] = -1);
      await receiverFails('md_pair_decrypt_failed');
    });
    test('输完短码、写入之前服务器指纹变了', () async {
      await toCode();
      newLocal.fingerprint = bob.fp;
      await receiver.submitCode(sender.shortCode!);
      await receiverFails('md_pair_mismatch');
      expect(server.calls, isNot(contains('complete')));
    });
  });

  test('写公钥记录失败：身份钥和群密钥都还原', () async {
    await toCode();
    final service = KeyMigrationService();
    // 直接在导入服务上验证：alsoWrite 抛错时整体回滚
    newLocal.real = _FailingImport(service);
    await receiver.submitCode(sender.shortCode!);
    await receiverFails('md_pair_failed');
  });

  group('二维码', () {
    test('到期没人扫：换新会话和新密钥，旧码不能再用', () async {
      unawaited(receiver.start());
      await receiverAt(PairingReceiverStage.showingCode);
      final first = receiver.qr!;
      clock = clock.add(const Duration(seconds: 121));
      await until(() => receiver.qr != null && receiver.qr != first);
      final a = PairingQr.decode(first), b = PairingQr.decode(receiver.qr!);
      expect(b.pairingId, isNot(a.pairingId));
      expect(b.secret, isNot(a.secret));
      expect(b.ephemeralPublicKey, isNot(a.ephemeralPublicKey));
      await sender.onScanned(first);
      expect(sender.errorKey, 'md_auth_not_found');
    });
    test('拿到密文后停掉换码计时，过期就作废', () async {
      await toCode();
      clock = clock.add(const Duration(seconds: 119));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(receiver.stage, PairingReceiverStage.enterCode);
      expect(server.calls.where((c) => c == 'create').length, 1);
      final code = sender.shortCode!;
      clock = clock.add(const Duration(seconds: 2));
      await receiver.submitCode(code);
      await receiverFails('md_pair_expired');
      await senderAt(PairingSenderStage.unconfirmed);
    });
    test('会话提前没了：停下，不反复建会话', () async {
      unawaited(receiver.start());
      await receiverAt(PairingReceiverStage.showingCode);
      server.sessions.clear();
      await receiverFails('md_pair_expired');
      expect(server.calls.where((c) => c == 'create').length, 1);
    });
    test('频繁、没有密码', () async {
      for (final (code, key) in [
        (PairingApiException.codeTooFrequent, 'md_pair_too_frequent'),
        (PairingApiException.codePasswordNotSet, 'md_pair_need_password'),
      ]) {
        server.failure = (_, __) => PairingApiException(code);
        await receiver.start();
        await receiverFails(key);
      }
    });
  });

  group('切后台', () {
    test('显示二维码时作废，回来换新码', () async {
      unawaited(receiver.start());
      await receiverAt(PairingReceiverStage.showingCode);
      final first = receiver.qr;
      receiver.onBackground();
      expect(receiver.qr, isNull);
      await until(() => server.sessions.isEmpty);
      receiver.onForeground();
      await receiverAt(PairingReceiverStage.showingCode);
      expect(receiver.qr, isNot(first));
    });
    test('核对期间（还没查到指纹）作废，回来换新码', () async {
      newLocal.offline = true;
      await scan();
      unawaited(sender.authorize());
      await receiverAt(PairingReceiverStage.verifying);
      receiver.onBackground();
      expect(receiver.stage, PairingReceiverStage.creating);
      await until(() => server.sessions.isEmpty);
      newLocal.offline = false;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(server.calls, isNot(contains('received')));
      receiver.onForeground();
      await receiverAt(PairingReceiverStage.showingCode);
      await until(() => server.calls.where((c) => c == 'create').length == 2);
    });
    test('输入短码时不作废，能继续完成', () async {
      await toCode();
      receiver
        ..onBackground()
        ..onForeground();
      await receiver.submitCode(sender.shortCode!);
      expect(receiver.stage, PairingReceiverStage.imported);
    });
    test('输入短码时在后台待到过期，回来立即作废', () async {
      await toCode();
      receiver.onBackground();
      clock = clock.add(const Duration(seconds: 121));
      receiver.onForeground();
      expect(receiver.stage, PairingReceiverStage.failed);
      await receiverFails('md_pair_expired');
    });
  });

  group('网络中断', () {
    test('轮询时断网不作废，恢复后继续', () async {
      var down = true;
      server.failure = (call, _) => down && (call == 'get' || call == 'peer')
          ? const PairingNetworkException()
          : null;
      unawaited(receiver.start());
      await receiverAt(PairingReceiverStage.showingCode);
      await until(() => server.calls.where((c) => c == 'get').length > 3);
      expect(receiver.stage, PairingReceiverStage.showingCode);
      down = false;
      await sender.onScanned(receiver.qr!);
      down = true;
      unawaited(sender.authorize());
      await senderAt(PairingSenderStage.waiting);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      down = false;
      await senderAt(PairingSenderStage.showingCode);
    });
    test('发载荷、交随机数的答复丢了：重试后照常完成，随机数不变', () async {
      final lost = <String>{};
      server.failure = (call, handled) =>
          handled && (call == 'payload' || call == 'received') && lost.add(call)
              ? const PairingNetworkException()
              : null;
      await toCode();
      expect(lost, {'payload', 'received'});
      await receiver.submitCode(sender.shortCode!);
      expect(receiver.stage, PairingReceiverStage.imported);
    });
    test('断网后才取到密文：输入期限仍按服务器收到密文的时间算', () async {
      var down = false;
      server.failure = (call, _) =>
          down && call == 'get' ? const PairingNetworkException() : null;
      await scan();
      down = true;
      unawaited(sender.authorize());
      await senderAt(PairingSenderStage.waiting);
      clock = clock.add(const Duration(seconds: 60));
      down = false;
      await senderAt(PairingSenderStage.showingCode);
      await receiverAt(PairingReceiverStage.enterCode);
      final code = sender.shortCode!;
      // 服务器上的会话在第 120 秒过期
      clock = clock.add(const Duration(seconds: 61));
      await receiver.submitCode(code);
      await receiverFails('md_pair_expired');
    });
    test('密文发出去就没有答复：显示未能确认，并通知服务器作废', () async {
      server.failure = (call, _) =>
          call == 'payload' ? const PairingNetworkException() : null;
      await scan();
      unawaited(sender.authorize());
      await until(() => server.calls.contains('payload'));
      expect(sender.stage, PairingSenderStage.sending);
      clock = clock.add(const Duration(seconds: 121));
      await senderAt(PairingSenderStage.unconfirmed);
      expect(sender.errorKey, isNull);
      await until(() => server.calls.contains('cancel'));
    });
    test('答复丢了、重试时会话已经没了：不能说二维码失效', () async {
      server.failure = (call, handled) {
        if (call != 'payload' || !handled) return null;
        server.sessions.clear();
        return const PairingNetworkException();
      };
      await scan();
      unawaited(sender.authorize());
      await senderAt(PairingSenderStage.unconfirmed);
      expect(server.calls.where((c) => c == 'payload').length, 2);
      await until(() => server.calls.contains('cancel'));
    });
    test('完成通知一直发不出去：本机照样算导入成功，旧设备显示未能确认', () async {
      await toCode();
      server.failure = (call, _) =>
          call == 'complete' ? const PairingNetworkException() : null;
      await receiver.submitCode(sender.shortCode!);
      expect(receiver.stage, PairingReceiverStage.imported);
      expect(signal.hasIdentityKey(), isTrue);
      clock = clock.add(const Duration(seconds: 131));
      await senderAt(PairingSenderStage.unconfirmed);
    });
  });

  group('离开页面和换账号', () {
    test('新设备离开：停止轮询，作废会话', () async {
      unawaited(receiver.start());
      await receiverAt(PairingReceiverStage.showingCode);
      receiver.dispose();
      await until(() => server.sessions.isEmpty);
      final calls = server.calls.length;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(server.calls.length, calls);
    });
    test('旧设备离开：停止轮询', () async {
      await toCode();
      sender.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final peers = server.calls.where((c) => c == 'peer').length;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(server.calls.where((c) => c == 'peer').length, peers);
    });
    test('输入短码时账号变了：不写入，也不用新账号发请求', () async {
      await toCode();
      final code = sender.shortCode!;
      newLocal.uid = uid + 1;
      await receiver.submitCode(code);
      await receiverFails('md_pair_failed');
      expect(server.calls, isNot(contains('cancel')));
    });
    test('排队等写入锁时登录态没了：写进去的不能是清零的私钥', () async {
      // 间隔要长：输入短码时的过期检查还在等待，账号变化后才醒来
      receiver.dispose();
      receiver = PairingReceiver(
          api: server,
          local: newLocal,
          now: () => clock,
          pollInterval: const Duration(milliseconds: 150));
      await toCode();
      newLocal.onImport = () async {
        unawaited(signal.runWithKeyWriteLock(
            () => Future<void>.delayed(const Duration(milliseconds: 400))));
      };
      // 等微任务都跑完才执行：那时已经核对完指纹，正在等锁
      newLocal.onFingerprint = () => Timer.run(() => newLocal.uid = null);
      await receiver.submitCode(sender.shortCode!);
      expect(receiver.stage, PairingReceiverStage.imported);
      final stored = jsonDecode(
          keys.get('${prefixOf(uid)}local_keypair') as String) as Map;
      expect(stored['privateKey'],
          base64Encode(await me.pair.extractPrivateKeyBytes()));
    });
    test('查指纹之前登录态没了：不写入', () async {
      await toCode();
      final code = sender.shortCode!;
      newLocal.onImport = () async {
        newLocal.uid = null;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      };
      await receiver.submitCode(code);
      await receiverFails('md_pair_failed');
    });
  });

  group('旧设备', () {
    Future<String> qrFor(int userId) async => PairingQr(
            userId: userId,
            pairingId: 'b' * 32,
            ephemeralPublicKey: bob.key.bytes,
            secret: Uint8List(32))
        .encode();

    test('不是授权码、别的账号的码：留在扫码页，不联网', () async {
      await sender.onScanned('https://example.com');
      expect(sender.errorKey, 'md_auth_scan_invalid');
      await sender.onScanned(await qrFor(uid + 1));
      expect(sender.errorKey, 'md_auth_scan_other_account');
      expect(sender.stage, PairingSenderStage.scanning);
      expect(server.calls, isEmpty);
    });
    test('本机不是 ready：扫码和授权都拒绝', () async {
      await scan();
      oldLocal.ready = false;
      await sender.authorize();
      expect(sender.errorKey, 'md_auth_gate_blocked');
      sender.restart();
      await sender.onScanned(receiver.qr!);
      expect(sender.errorKey, 'md_auth_gate_blocked');
      expect(server.calls, isNot(contains('payload')));
    });
    test('会话不是 waiting', () async {
      server.tamper = (call, reply) =>
          call == 'peer' ? {...reply, 'status': 'delivered'} : reply;
      unawaited(receiver.start());
      await receiverAt(PairingReceiverStage.showingCode);
      await sender.onScanned(receiver.qr!);
      expect(sender.errorKey, 'md_auth_not_found');
    });
    test('真实状态：待授权、指纹不一致、没有登录都不能授权', () async {
      const local = PairingLocal();
      await keys.put('${prefixOf(uid)}local_keypair', await me.storedJson());
      await signal.invalidateIdentityKeyCaches();
      expect(local.canAuthorize, isTrue);
      await user.put('auth_state', 'pending');
      expect(local.canAuthorize, isFalse);
      await user.put('auth_state', 'full');
      await makeReadOnly(uid);
      expect(local.canAuthorize, isFalse);
      await expectLater(local.exportPayload(), throwsStateError);
      await user.put('user_id', uid + 1);
      expect(local.userId, isNull);
    });
  });
}

/// 写完身份钥和群密钥之后，第三步抛错。
class _FailingImport extends PairingLocal {
  const _FailingImport(this.service);
  final KeyMigrationService service;

  @override
  Future<void> importPayload(PairingPayload payload,
      {required int userId,
      required Future<String?> Function() fetchServerFingerprint}) async {
    await service.importPayload(
      migrationPayloadOf(payload),
      currentUserId: userId,
      fetchServerFingerprint: fetchServerFingerprint,
      alsoWrite: () async {
        expect(SignalProtocolService().hasIdentityKey(), isTrue);
        throw const FileSystemException('disk full');
      },
    );
  }
}
