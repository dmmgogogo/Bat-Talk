// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/e2ee/e2ee_primitives.dart';
import 'package:bat_talk/services/e2ee/message_codec_v3.dart';

import 'e2ee_test_helpers.dart';

void main() {
  final session = vectorBytes('session');
  final groupKey = vectorBytes('group');
  final mid = vectorBytes('mid');
  final iv = vectorBytes('iv');
  final fpA = vectors['fpA'] as String;
  final fpB = vectors['fpB'] as String;
  final a = vectors['A'] as int;
  final b = vectors['B'] as int;
  final gid = vectors['gid'] as int;
  final kv = vectors['kv'] as int;
  final t = vectors['t'] as int;
  final text = vectors['text'] as String;
  final malformed = throwsA(anyOf(
      isA<E2eeMalformedException>(), isA<E2eeUnsupportedVersionException>()));
  final authFailed = throwsType<E2eeAuthenticationException>();
  Matcher mismatch(String field) => throwsA(isA<E2eeContextMismatchException>()
      .having((e) => e.field, 'field', field));

  /// 逐字节翻转外层 JSON、逐长度截断，都只能得到本模块的异常。
  Future<void> scan(
      String content, Future<Object?> Function(String) decrypt) async {
    final raw = base64Decode(content);
    for (var i = 0; i < raw.length; i++) {
      final flipped = Uint8List.fromList(raw)..[i] ^= 1;
      await expectLater(
          () => decrypt(base64Encode(flipped)), throwsType<E2eeException>(),
          reason: '翻转第 $i 字节');
      await expectLater(() => decrypt(base64Encode(raw.sublist(0, i))),
          throwsType<E2eeException>(),
          reason: '截断到 $i 字节');
    }
  }

  group('私聊 v3', () {
    final vector = vectors['private'] as Map<String, dynamic>;
    final content = vector['content'] as String;

    Future<String> encrypt({int? sid, int? rid, String? sfp}) =>
        encryptPrivateV3(
          plaintext: text,
          sessionKey: session,
          senderId: sid ?? a,
          recipientId: rid ?? b,
          messageType: t,
          mid: mid,
          senderFingerprint: sfp ?? fpA,
          recipientFingerprint: fpB,
          fixedIv: FixedIv(iv),
        );

    // 默认是接收方 B 的视角：服务器说这条是 A 发的
    Future<String> decrypt(
      String content, {
      Uint8List? key,
      int? sender,
      int? me,
      int? peer,
      int? type,
      String? sfp,
      String? rfp,
    }) async =>
        (await decryptPrivateV3(
          envelope: parsePrivateV3(content),
          sessionKey: key ?? session,
          expectedSenderId: sender ?? a,
          myUserId: me ?? b,
          peerUserId: peer ?? a,
          expectedMessageType: type ?? t,
          expectedSenderFingerprint: sfp ?? fpA,
          expectedRecipientFingerprint: rfp ?? fpB,
        ))
            .plaintext;

    test('info 和附加认证数据与 Python 向量逐字节一致', () {
      expect(hex(privateV3Info(senderId: a, recipientId: b)), vector['info']);
      expect(
          hex(privateV3Aad(
            senderId: a,
            recipientId: b,
            messageType: t,
            mid: mid,
            senderFingerprint: fpA,
            recipientFingerprint: fpB,
          )),
          vector['aad']);
    });

    test('加密结果与 Python 向量一致', () async {
      expect(await encrypt(), content);
    });

    test('解开 Python 向量，接收方和发送方视角都可以', () async {
      expect(await decrypt(content), text);
      expect(await decrypt(content, me: a, peer: b), text);
    });

    test('解密结果带已认证的 mid', () async {
      final result = await decryptPrivateV3(
        envelope: parsePrivateV3(content),
        sessionKey: session,
        expectedSenderId: a,
        myUserId: b,
        peerUserId: a,
        expectedMessageType: t,
        expectedSenderFingerprint: fpA,
        expectedRecipientFingerprint: fpB,
      );
      expect(result.mid, mid);
      expect(result.plaintext, text);
    });

    test('默认随机数：每次 mid 和 iv 都不同，能解开', () async {
      Future<String> once() => encryptPrivateV3(
            plaintext: '',
            sessionKey: session,
            senderId: a,
            recipientId: b,
            messageType: t,
            mid: newMessageId(),
            senderFingerprint: fpA,
            recipientFingerprint: fpB,
          );
      final first = await once();
      final second = await once();
      expect(await decrypt(first), '');
      expect(parsePrivateV3(first).mid, isNot(parsePrivateV3(second).mid));
      expect(parsePrivateV3(first).iv, isNot(parsePrivateV3(second).iv));
    });

    // 篡改用当前代码现场加密的内容，不用固定向量：附加认证数据的构造一旦改动，
    // 固定向量本来就解不开，篡改测试会因为错误的原因通过
    late String sealed;
    setUpAll(() async {
      sealed = await encrypt();
      expect(await decrypt(sealed), text);
    });

    // 攻击者改了信封，同时让服务器标明的值跟着改，期望值检查拦不住，只能靠认证
    final tampered = <String, Future<String> Function()>{
      '发送者': () => decrypt(editEnvelope(sealed, (j) => j['sid'] = 9),
          sender: 9, peer: 9),
      '接收者': () => decrypt(editEnvelope(sealed, (j) => j['rid'] = 9), me: 9),
      '类型': () => decrypt(editEnvelope(sealed, (j) => j['t'] = 9), type: 9),
      'mid': () => decrypt(editEnvelope(sealed, (j) => flipByte(j, 'mid', 0))),
      '发送者指纹': () => decrypt(editEnvelope(sealed, (j) => j['sfp'] = '0' * 16),
          sfp: '0' * 16),
      '接收者指纹': () => decrypt(editEnvelope(sealed, (j) => j['rfp'] = '0' * 16),
          rfp: '0' * 16),
      'iv': () => decrypt(editEnvelope(sealed, (j) => flipByte(j, 'iv', 0))),
      '密文': () =>
          decrypt(editEnvelope(sealed, (j) => flipByte(j, 'ciphertext', 0))),
      '标签': () =>
          decrypt(editEnvelope(sealed, (j) => flipByte(j, 'ciphertext', -1))),
      '会话密钥': () => decrypt(sealed, key: groupKey),
    };
    tampered.forEach((name, run) {
      test('篡改$name：认证失败', () => expectLater(run, authFailed));
    });

    test('信封自洽但与期望不符：按字段拒绝', () async {
      await expectLater(() => decrypt(content, sender: b), mismatch('sid'));
      await expectLater(() => decrypt(content, me: 9), mismatch('rid'));
      await expectLater(
          () => decrypt(content, me: a, peer: 9), mismatch('rid'));
      await expectLater(() => decrypt(content, type: 1), mismatch('t'));
      await expectLater(() => decrypt(content, sfp: '0' * 16), mismatch('sfp'));
      await expectLater(() => decrypt(content, rfp: '0' * 16), mismatch('rfp'));
    });

    test('反射：A 发的消息不能冒充 B 发给 A 的', () async {
      // 服务器把 A 自己的消息原样退回，标成 B 发的
      await expectLater(
          () => decrypt(sealed, sender: b, me: a, peer: b), mismatch('sid'));
      // 再把信封里的双方（和指纹）对调
      final swapped = editEnvelope(sealed, (j) {
        j['sid'] = b;
        j['rid'] = a;
        j['sfp'] = fpB;
        j['rfp'] = fpA;
      });
      await expectLater(
          () => decrypt(swapped, sender: b, me: a, peer: b, sfp: fpB, rfp: fpA),
          authFailed);
    });

    malformedEnvelopes(content).forEach((name, bad) {
      test('畸形：$name', () => expectLater(() => decrypt(bad), malformed));
    });

    test('畸形：指纹大写、mid 长度不对、密文短于标签', () async {
      for (final edit in <void Function(Map<String, dynamic>)>[
        (j) => j['sfp'] = 'A' * 16,
        (j) => j['rfp'] = '${j['rfp']}\n',
        (j) => j['mid'] = base64Encode(Uint8List(15)),
        (j) => j['ciphertext'] = base64Encode(Uint8List(15)),
        (j) => j['t'] = 0x100000000,
      ]) {
        await expectLater(() => decrypt(editEnvelope(content, edit)),
            throwsType<E2eeMalformedException>());
      }
    });

    test('Base64 的其他写法被拒绝，同一个 mid 只有一种写法', () async {
      final urlSafe = editEnvelope(content, (j) {
        final bytes = Uint8List(16)..fillRange(0, 16, 0xFF);
        j['mid'] = base64Url.encode(bytes);
      });
      await expectLater(
          () => decrypt(urlSafe), throwsType<E2eeMalformedException>());
      await expectLater(
          () => decrypt(editEnvelope(content,
              (j) => j['mid'] = (j['mid'] as String).replaceAll('=', '%3D'))),
          throwsType<E2eeMalformedException>());
    });

    test('逐字节翻转和截断', () => scan(content, decrypt));

    test('旧格式：带着版本号抛出，调用方可以分流', () {
      Matcher version(int? v) => throwsA(isA<E2eeUnsupportedVersionException>()
          .having((e) => e.version, 'version', v));
      expect(() => parsePrivateV3(editEnvelope(content, (j) => j['v'] = 2)),
          version(2));
      expect(() => parsePrivateV3(editEnvelope(content, (j) => j.remove('v'))),
          version(null));
    });

    test('加密参数不合法', () async {
      final invalid = throwsType<E2eeInvalidInputException>();
      await expectLater(() => encrypt(sid: -1), invalid);
      await expectLater(() => encrypt(rid: -1), invalid);
      await expectLater(() => encrypt(sfp: fpA.toUpperCase()), invalid);
      await expectLater(() => decrypt(content, key: Uint8List(16)), invalid);
    });

    test('明文不是合法 UTF-8 时抛自定义异常', () async {
      final raw = await seal(
        inputKey: session,
        info: privateV3Info(senderId: a, recipientId: b),
        aad: privateV3Aad(
          senderId: a,
          recipientId: b,
          messageType: t,
          mid: mid,
          senderFingerprint: fpA,
          recipientFingerprint: fpB,
        ),
        fixedIv: FixedIv(iv),
        plaintext: [0xFF, 0xFE],
      );
      final bad = editEnvelope(
          content, (j) => j['ciphertext'] = base64Encode(raw.ciphertext));
      await expectLater(
          () => decrypt(bad), throwsType<E2eeMalformedException>());
    });

    test('异常信息不含密钥、密文和明文', () async {
      final bad = base64Encode(utf8.encode('{"secret-text'));
      for (final run in [
        () => decrypt(bad),
        () => decrypt(content, key: groupKey),
        () => decrypt(content, sender: 9),
      ]) {
        try {
          await run();
          fail('应当抛异常');
        } on E2eeException catch (e) {
          expect(e.toString(), isNot(contains('secret-text')));
          expect(e.toString(), isNot(contains(base64Encode(groupKey))));
          expect(e.toString().length, lessThan(80));
        }
      }
    });
  });

  group('群聊 v3', () {
    final vector = vectors['groupMsg'] as Map<String, dynamic>;
    final content = vector['content'] as String;

    Future<String> decrypt(
      String content, {
      Uint8List? key,
      int? version,
      int? groupId,
      int? sender,
      int? type,
    }) async =>
        (await decryptGroupV3(
          envelope: parseGroupV3(content),
          groupKey: key ?? groupKey,
          groupKeyVersion: version ?? kv,
          expectedGroupId: groupId ?? gid,
          expectedSenderId: sender ?? b,
          expectedMessageType: type ?? t,
        ))
            .plaintext;

    Future<String> encrypt() => encryptGroupV3(
          plaintext: text,
          groupKey: groupKey,
          groupId: gid,
          senderId: b,
          messageType: t,
          mid: mid,
          keyVersion: kv,
          fixedIv: FixedIv(iv),
        );

    test('info 和附加认证数据与 Python 向量逐字节一致', () {
      expect(hex(groupV3Info(groupId: gid, senderId: b, keyVersion: kv)),
          vector['info']);
      expect(
          hex(groupV3Aad(
            groupId: gid,
            senderId: b,
            messageType: t,
            mid: mid,
            keyVersion: kv,
          )),
          vector['aad']);
    });

    test('与 Python 向量双向一致', () async {
      expect(await encrypt(), content);
      expect(parseGroupV3(content).keyVersion, kv);
      final result = await decryptGroupV3(
        envelope: parseGroupV3(content),
        groupKey: groupKey,
        groupKeyVersion: kv,
        expectedGroupId: gid,
        expectedSenderId: b,
        expectedMessageType: t,
      );
      expect(result.mid, mid);
      expect(await decrypt(content), text);
    });

    // 篡改用当前代码现场加密的内容，不用固定向量：附加认证数据的构造一旦改动，
    // 固定向量本来就解不开，篡改测试会因为错误的原因通过
    late String sealed;
    setUpAll(() async {
      sealed = await encrypt();
      expect(await decrypt(sealed), text);
    });

    final tampered = <String, Future<String> Function()>{
      'gid': () =>
          decrypt(editEnvelope(sealed, (j) => j['gid'] = 9), groupId: 9),
      '发送者（反射或冒充其他成员）': () =>
          decrypt(editEnvelope(sealed, (j) => j['sid'] = 9), sender: 9),
      '类型': () => decrypt(editEnvelope(sealed, (j) => j['t'] = 9), type: 9),
      'mid': () => decrypt(editEnvelope(sealed, (j) => flipByte(j, 'mid', 0))),
      'kv': () => decrypt(editEnvelope(sealed, (j) => j['kv'] = 9), version: 9),
      'iv': () => decrypt(editEnvelope(sealed, (j) => flipByte(j, 'iv', 0))),
      '密文': () =>
          decrypt(editEnvelope(sealed, (j) => flipByte(j, 'ciphertext', 0))),
      '标签': () =>
          decrypt(editEnvelope(sealed, (j) => flipByte(j, 'ciphertext', -1))),
      '群密钥': () => decrypt(sealed, key: session),
    };
    tampered.forEach((name, run) {
      test('篡改$name：认证失败', () => expectLater(run, authFailed));
    });

    test('信封自洽但与期望不符：按字段拒绝', () async {
      await expectLater(() => decrypt(content, groupId: 9), mismatch('gid'));
      await expectLater(() => decrypt(content, sender: a), mismatch('sid'));
      await expectLater(() => decrypt(content, type: 1), mismatch('t'));
      await expectLater(() => decrypt(content, version: 9), mismatch('kv'));
    });

    malformedEnvelopes(content).forEach((name, bad) {
      test('畸形：$name', () => expectLater(() => decrypt(bad), malformed));
    });

    test('逐字节翻转和截断', () => scan(content, decrypt));
  });

  group('群密钥包裹 v3', () {
    final vector = vectors['wrap'] as Map<String, dynamic>;
    final content = vector['content'] as String;

    Future<Uint8List> unwrap(
      String content, {
      Uint8List? key,
      int? groupId,
      int? version,
      int? from,
      int? to,
    }) =>
        unwrapGroupKeyV3(
          content: content,
          sessionKey: key ?? session,
          groupId: groupId ?? gid,
          keyVersion: version ?? kv,
          distributorId: from ?? a,
          recipientId: to ?? b,
        );

    Future<String> encrypt() => wrapGroupKeyV3(
          groupKey: groupKey,
          sessionKey: session,
          groupId: gid,
          keyVersion: kv,
          distributorId: a,
          recipientId: b,
          fixedIv: FixedIv(iv),
        );

    test('info 和附加认证数据与 Python 向量逐字节一致', () {
      expect(hex(groupKeyV3Info(distributorId: a, recipientId: b)),
          vector['info']);
      expect(
          hex(groupKeyV3Aad(
            groupId: gid,
            keyVersion: kv,
            distributorId: a,
            recipientId: b,
          )),
          vector['aad']);
    });

    test('与 Python 向量双向一致', () async {
      expect(await encrypt(), content);
      expect(await unwrap(content), groupKey);
    });

    // 篡改用当前代码现场加密的内容，不用固定向量：附加认证数据的构造一旦改动，
    // 固定向量本来就解不开，篡改测试会因为错误的原因通过
    late String sealed;
    setUpAll(() async {
      sealed = await encrypt();
      expect(await unwrap(sealed), groupKey);
    });

    final tampered = <String, Future<Uint8List> Function()>{
      'gid': () => unwrap(sealed, groupId: 9),
      'kv': () => unwrap(sealed, version: 9),
      '分发者': () => unwrap(sealed, from: 9),
      '接收者': () => unwrap(sealed, to: 9),
      '方向（反射）': () => unwrap(sealed, from: b, to: a),
      'iv': () => unwrap(editEnvelope(sealed, (j) => flipByte(j, 'iv', 0))),
      '密文': () =>
          unwrap(editEnvelope(sealed, (j) => flipByte(j, 'ciphertext', 0))),
      '标签': () =>
          unwrap(editEnvelope(sealed, (j) => flipByte(j, 'ciphertext', -1))),
      '会话密钥': () => unwrap(sealed, key: groupKey),
    };
    tampered.forEach((name, run) {
      test('篡改$name：认证失败', () => expectLater(run, authFailed));
    });

    malformedEnvelopes(content).forEach((name, bad) {
      test('畸形：$name', () => expectLater(() => unwrap(bad), malformed));
    });

    test('逐字节翻转和截断', () => scan(content, unwrap));

    test('群密钥长度不对：包裹时和解开后都拒绝', () async {
      await expectLater(
          () => wrapGroupKeyV3(
                groupKey: Uint8List(31),
                sessionKey: session,
                groupId: gid,
                keyVersion: kv,
                distributorId: a,
                recipientId: b,
              ),
          throwsType<E2eeInvalidInputException>());
      final short = await seal(
        inputKey: session,
        fixedIv: FixedIv(iv),
        info: groupKeyV3Info(distributorId: a, recipientId: b),
        aad: groupKeyV3Aad(
            groupId: gid, keyVersion: kv, distributorId: a, recipientId: b),
        plaintext: Uint8List(31),
      );
      await expectLater(
          () => unwrap(base64Encode(utf8.encode(jsonEncode({
                'v': 3,
                'iv': base64Encode(iv),
                'ciphertext': base64Encode(short.ciphertext),
              })))),
          throwsType<E2eeMalformedException>());
    });
  });
}
