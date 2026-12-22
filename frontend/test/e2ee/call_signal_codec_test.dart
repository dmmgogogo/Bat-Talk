import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:bat_talk/services/e2ee/call_signal_codec.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/e2ee/e2ee_primitives.dart';
import 'package:bat_talk/utils/sas_emoji.dart';

import 'e2ee_test_helpers.dart';

void main() {
  final session = vectorBytes('session');
  final iv = vectorBytes('iv');
  final a = vectors['A'] as int;
  final b = vectors['B'] as int;
  final callId = vectors['callId'] as String;
  final otherCallId = 'f' * 32;
  final ts = vectors['ts'] as int;
  final now = DateTime.fromMillisecondsSinceEpoch(ts);
  final sdpA = vectors['sdpA'] as String;
  final sdpB = vectors['sdpB'] as String;
  final candidate = vectors['candidate'] as String;
  Map<String, dynamic> vector(String name) =>
      vectors[name] as Map<String, dynamic>;
  final offer = vector('offer')['content'] as String;
  final answer = vector('answer')['content'] as String;
  final ice = vector('ice')['content'] as String;

  final authFailed = throwsType<E2eeAuthenticationException>();
  final malformedType = throwsType<E2eeMalformedException>();
  Matcher mismatch(String field) => throwsA(isA<E2eeContextMismatchException>()
      .having((e) => e.field, 'field', field));

  Future<String> openOffer(String content,
          {Uint8List? key, String? id, int? from, int? to, DateTime? at}) =>
      decryptCallOffer(
        ciphertext: content,
        sessionKey: key ?? session,
        expectedCallId: id ?? callId,
        expectedFromUserId: from ?? a,
        expectedToUserId: to ?? b,
        now: at ?? now,
      );
  Future<String> openAnswer(String content,
          {String? sentOffer, String? id, int? from, int? to}) =>
      decryptCallAnswer(
        ciphertext: content,
        sentOfferCiphertext: sentOffer ?? offer,
        sessionKey: session,
        expectedCallId: id ?? callId,
        expectedFromUserId: from ?? b,
        expectedToUserId: to ?? a,
      );
  Future<DecryptedCallIce> openIce(String content,
          {String? id, int? from, int? to}) =>
      decryptCallIce(
        ciphertext: content,
        sessionKey: session,
        expectedCallId: id ?? callId,
        expectedFromUserId: from ?? a,
        expectedToUserId: to ?? b,
      );
  Future<String> sealOffer({DateTime? at}) => encryptCallOffer(
        sdp: sdpA,
        sessionKey: session,
        callId: callId,
        fromUserId: a,
        toUserId: b,
        now: at ?? now,
        random: FixedRandom(iv),
      );
  Future<String> sealIce(int seq, {String? id}) => encryptCallIce(
        candidate: CallIceCandidate(candidate: candidate),
        seq: seq,
        sessionKey: session,
        callId: id ?? callId,
        fromUserId: a,
        toUserId: b,
        now: now,
      );

  group('向量', () {
    test('info 和附加认证数据与 Python 向量逐字节一致', () {
      for (final (name, type, from, to, seq) in [
        ('offer', CallSignalType.offer, a, b, 0),
        ('answer', CallSignalType.answer, b, a, 0),
        ('ice', CallSignalType.ice, a, b, 7),
      ]) {
        expect(hex(callSignalInfo(fromUserId: from, toUserId: to)),
            vector(name)['info']);
        expect(
            hex(callSignalAad(
              callId: callId,
              fromUserId: from,
              toUserId: to,
              type: type,
              seq: seq,
              ts: ts,
            )),
            vector(name)['aad']);
      }
    });

    test('offer 双向一致', () async {
      expect(await sealOffer(), offer);
      expect(await openOffer(offer), sdpA);
      expect(hex(callOfferHash(offer)), vectors['offerHash']);
    });

    test('answer 双向一致', () async {
      expect(
          await encryptCallAnswer(
            sdp: sdpB,
            offerCiphertext: offer,
            sessionKey: session,
            callId: callId,
            fromUserId: b,
            toUserId: a,
            now: now,
            random: FixedRandom(iv),
          ),
          answer);
      expect(await openAnswer(answer), sdpB);
    });

    test('ICE 双向一致', () async {
      expect(
          await encryptCallIce(
            candidate: CallIceCandidate(
                candidate: candidate, sdpMid: '0', sdpMLineIndex: 0),
            seq: 7,
            sessionKey: session,
            callId: callId,
            fromUserId: a,
            toUserId: b,
            now: now,
            random: FixedRandom(iv),
          ),
          ice);
      final opened = await openIce(ice);
      expect(opened.seq, 7);
      expect(opened.candidate.candidate, candidate);
      expect(opened.candidate.sdpMid, '0');
      expect(opened.candidate.sdpMLineIndex, 0);
    });

    test('ICE 的 sdpMid 和 sdpMLineIndex 可以为 null', () async {
      final opened = await openIce(await sealIce(1));
      expect(opened.candidate.sdpMid, isNull);
      expect(opened.candidate.sdpMLineIndex, isNull);
    });
  });

  group('篡改', () {
    // 篡改用当前代码现场加密的内容，不用固定向量：附加认证数据的构造一旦改动，
    // 固定向量本来就解不开，篡改测试会因为错误的原因通过
    late String sealedOffer, sealedAnswer, sealedIce;
    setUpAll(() async {
      sealedOffer = await sealOffer();
      sealedAnswer = await encryptCallAnswer(
        sdp: sdpB,
        offerCiphertext: offer,
        sessionKey: session,
        callId: callId,
        fromUserId: b,
        toUserId: a,
        now: now,
      );
      sealedIce = await sealIce(7);
      expect(await openOffer(sealedOffer), sdpA);
      expect(await openAnswer(sealedAnswer), sdpB);
      expect((await openIce(sealedIce)).seq, 7);
    });

    final cases = <String, Future<Object?> Function()>{
      'call_id': () => openOffer(sealedOffer, id: otherCallId),
      '发起方': () => openOffer(sealedOffer, from: 9),
      '接收方': () => openOffer(sealedOffer, to: 9),
      '方向（反射）': () => openOffer(sealedOffer, from: b, to: a),
      'ts': () => openOffer(editEnvelope(sealedOffer, (j) => j['ts'] = ts + 1)),
      'iv': () =>
          openOffer(editEnvelope(sealedOffer, (j) => flipByte(j, 'iv', 0))),
      '密文': () =>
          openOffer(editEnvelope(sealedOffer, (j) => flipByte(j, 'ct', 0))),
      '标签': () =>
          openOffer(editEnvelope(sealedOffer, (j) => flipByte(j, 'ct', -1))),
      '会话密钥': () => openOffer(sealedOffer, key: vectorBytes('group')),
      'answer 的 call_id': () => openAnswer(sealedAnswer, id: otherCallId),
      'answer 的方向（反射）': () => openAnswer(sealedAnswer, from: a, to: b),
      'ICE 的 seq': () => openIce(editEnvelope(sealedIce, (j) => j['seq'] = 8)),
      'ICE 的 call_id': () => openIce(sealedIce, id: otherCallId),
      'ICE 的方向（反射）': () => openIce(sealedIce, from: b, to: a),
      '信令类型：offer 当 answer': () => openAnswer(sealedOffer, from: a, to: b),
      '信令类型：offer 改 seq 当 ICE': () =>
          openIce(editEnvelope(sealedOffer, (j) => j['seq'] = 1)),
    };
    cases.forEach((name, run) {
      test('$name：认证失败', () => expectLater(run, authFailed));
    });

    test('answer 必须对应自己发出的 offer', () async {
      final other = await sealOffer(at: now.add(const Duration(seconds: 1)));
      await expectLater(
          () => openAnswer(answer, sentOffer: other), mismatch('offer_sha256'));
    });

    test('seq 与类型不符', () async {
      await expectLater(
          () => openOffer(editEnvelope(offer, (j) => j['seq'] = 1)),
          mismatch('seq'));
      await expectLater(
          () => openAnswer(editEnvelope(answer, (j) => j['seq'] = 1)),
          mismatch('seq'));
      await expectLater(() => openIce(editEnvelope(ice, (j) => j['seq'] = 0)),
          mismatch('seq'));
      for (final seq in [0, -1, 0x100000000]) {
        await expectLater(
            () => sealIce(seq), throwsType<E2eeInvalidInputException>());
      }
    });
  });

  group('offer 时间', () {
    const limit = Duration(minutes: 5);
    const ms = Duration(milliseconds: 1);
    test('正好 5 分钟接受，多 1 毫秒拒绝，前后都一样', () async {
      expect(await openOffer(offer, at: now.add(limit)), sdpA);
      expect(await openOffer(offer, at: now.subtract(limit)), sdpA);
      final skew = throwsType<E2eeClockSkewException>();
      await expectLater(() => openOffer(offer, at: now.add(limit + ms)), skew);
      await expectLater(
          () => openOffer(offer, at: now.subtract(limit + ms)), skew);
    });

    test('被改过时间的 offer 报认证失败，不报时钟问题', () async {
      await expectLater(
          () => openOffer(editEnvelope(offer, (j) => j['ts'] = 0)), authFailed);
    });
  });

  group('畸形输入', () {
    final malformed = throwsA(anyOf(
        isA<E2eeMalformedException>(), isA<E2eeUnsupportedVersionException>()));
    for (final (name, content, open)
        in <(String, String, Future<Object?> Function(String))>[
      ('offer', offer, openOffer),
      ('answer', answer, openAnswer),
      ('ice', ice, openIce),
    ]) {
      malformedEnvelopes(content).forEach((kind, bad) {
        test('$name $kind', () => expectLater(() => open(bad), malformed));
      });
    }

    test('现有的明文信令报畸形', () async {
      await expectLater(
          () => openOffer(jsonEncode({'sdp': sdpA, 'type': 'offer'})),
          malformedType);
    });

    test('call_id 不是 32 位小写十六进制', () async {
      for (final id in ['', '1790000000-12', 'F' * 32, '${'a' * 32}\n']) {
        await expectLater(() => openOffer(offer, id: id), malformedType);
        await expectLater(() => sealIce(1, id: id), malformedType);
      }
    });

    test('认证通过但明文结构不对，异常不带明文', () async {
      Future<String> sealed(CallSignalType type, String plaintext) async {
        final seq = type == CallSignalType.ice ? 1 : 0;
        final ct = await seal(
          inputKey: session,
          info: callSignalInfo(fromUserId: a, toUserId: b),
          aad: callSignalAad(
            callId: callId,
            fromUserId: a,
            toUserId: b,
            type: type,
            seq: seq,
            ts: ts,
          ),
          iv: iv,
          plaintext: utf8.encode(plaintext),
        );
        return encodeEnvelope({
          'v': 1,
          'iv': base64Encode(iv),
          'ct': base64Encode(ct),
          'ts': ts,
          'seq': seq,
        });
      }

      final noLeak = throwsA(isA<E2eeMalformedException>()
          .having((e) => e.toString(), 'toString', isNot(contains('SECRET'))));
      for (final bad in ['SECRET', '[]', '{}', '{"sdp":1}']) {
        final content = await sealed(CallSignalType.offer, bad);
        await expectLater(() => openOffer(content), noLeak);
      }
      for (final bad in [
        '{"sdp":"SECRET"}',
        '{"sdp":"SECRET","offer_sha256":"AAAA"}',
      ]) {
        final content = await sealed(CallSignalType.answer, bad);
        await expectLater(() => openAnswer(content, from: a, to: b), noLeak);
      }
      for (final bad in [
        '{"candidate":null}',
        '{"candidate":"SECRET","sdpMid":0}',
        '{"candidate":"SECRET","sdpMLineIndex":-1}',
        '{"candidate":"SECRET","sdpMLineIndex":"0"}',
      ]) {
        final content = await sealed(CallSignalType.ice, bad);
        await expectLater(() => openIce(content), noLeak);
      }
    });
  });

  group('DTLS 指纹', () {
    final hexA = List.generate(32, (i) => 'A$i'.padRight(2, '0')).map((e) {
      return e.substring(0, 2);
    }).join(':');
    final rejected = throwsType<E2eeDtlsFingerprintException>();

    test('会话级和媒体段都收集，规范化、去重、排序', () {
      expect(parseDtlsFingerprints(sdpA), hasLength(2));
      expect(
          parseDtlsFingerprints('a=fingerprint:SHA-256 $hexA\n'
              'a=fingerprint:sha-256 ${hexA.toLowerCase()}\r\n'),
          ['sha-256 $hexA']);
      final sorted = parseDtlsFingerprints(sdpA);
      expect(sorted, [...sorted]..sort());
    });

    for (final (name, sdp) in [
      ('没有指纹', 'v=0\r\nm=audio 9\r\n'),
      ('空 SDP', ''),
      ('sha-1', 'a=fingerprint:sha-1 $hexA\r\n'),
      (
        '同时有 sha-256 和 sha-512',
        'a=fingerprint:sha-256 $hexA\r\na=fingerprint:sha-512 $hexA:$hexA\r\n'
      ),
      ('长度不对', 'a=fingerprint:sha-256 ${hexA.substring(3)}\r\n'),
      ('没有冒号分隔', 'a=fingerprint:sha-256 ${hexA.replaceAll(':', '')}\r\n'),
      ('没有值', 'a=fingerprint:sha-256\r\n'),
      (
        '夹带写法异常的第二条',
        'a=fingerprint:sha-256 $hexA\r\n a=fingerprint:sha-256 $hexA\r\n'
      ),
      ('用单独的回车藏一条', 'a=mid:0\ra=fingerprint:sha-256 $hexA\r\n'),
    ]) {
      test(
          '拒绝：$name', () => expect(() => parseDtlsFingerprints(sdp), rejected));
    }
  });

  group('通话校验码', () {
    Uint8List digest(
            {Uint8List? key, String? id, String? local, String? remote}) =>
        callSasDigest(
          sessionKey: key ?? session,
          callId: id ?? callId,
          localSdp: local ?? sdpA,
          remoteSdp: remote ?? sdpB,
        );

    test('与 Python 向量一致，双方结果相同', () {
      expect(hex(digest()), vectors['sasDigest']);
      expect(digest(local: sdpB, remote: sdpA), digest());
      expect(
          callSasEmoji(
              sessionKey: session,
              callId: callId,
              localSdp: sdpA,
              remoteSdp: sdpB),
          [for (final i in vectors['sasIndexes'] as List) kSasEmoji[i as int]]);
    });

    test('密钥、call_id、任一方指纹变化，结果都变', () {
      final base = hex(digest());
      final mitm = sdpB.replaceFirst('01:02', '01:03');
      expect(mitm, isNot(sdpB));
      expect(hex(digest(key: vectorBytes('group'))), isNot(base));
      expect(hex(digest(id: otherCallId)), isNot(base));
      expect(hex(digest(remote: mitm)), isNot(base));
      expect(hex(digest(local: mitm, remote: sdpA)), isNot(base));
    });

    test('任何一方没有指纹都拒绝', () {
      final rejected = throwsType<E2eeDtlsFingerprintException>();
      expect(() => digest(local: 'v=0'), rejected);
      expect(() => digest(remote: 'v=0'), rejected);
    });
  });

  test('call_id 是 32 位小写十六进制，每次不同', () {
    expect(newCallId(random: FixedRandom(vectorBytes('mid'))),
        '101112131415161718191a1b1c1d1e1f');
    expect(newCallId(), matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(newCallId(), isNot(newCallId()));
  });
}
