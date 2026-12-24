// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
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
  final sas = vector('sas')['content'] as String;
  final rA = vectorBytes('rA');
  final rB = vectorBytes('rB');
  final commitment = callSasCommitment(callId: callId, callerRandom: rA);
  final ice = vector('ice')['content'] as String;

  final authFailed = throwsType<E2eeAuthenticationException>();
  final malformedType = throwsType<E2eeMalformedException>();
  Matcher mismatch(String field) => throwsA(isA<E2eeContextMismatchException>()
      .having((e) => e.field, 'field', field));

  Future<String> openOffer(String content,
          {Uint8List? key,
          String? id,
          int? from,
          int? to,
          DateTime? at}) async =>
      (await decryptCallOffer(
        ciphertext: content,
        sessionKey: key ?? session,
        expectedCallId: id ?? callId,
        expectedFromUserId: from ?? a,
        expectedToUserId: to ?? b,
        now: at ?? now,
      ))
          .sdp;
  Future<String> openAnswer(String content,
          {String? sentOffer, String? id, int? from, int? to}) async =>
      (await decryptCallAnswer(
        ciphertext: content,
        sentOfferCiphertext: sentOffer ?? offer,
        sessionKey: session,
        expectedCallId: id ?? callId,
        expectedFromUserId: from ?? b,
        expectedToUserId: to ?? a,
      ))
          .sdp;
  Future<Uint8List> openSas(String content,
          {Uint8List? commit, String? id, int? from, int? to}) =>
      decryptCallSas(
        ciphertext: content,
        sasCommitment: commit ?? commitment,
        sessionKey: session,
        expectedCallId: id ?? callId,
        expectedFromUserId: from ?? a,
        expectedToUserId: to ?? b,
      );
  Future<String> sealSas({Uint8List? random}) => encryptCallSas(
        callerRandom: random ?? rA,
        sessionKey: session,
        callId: callId,
        fromUserId: a,
        toUserId: b,
        now: now,
        fixedIv: FixedIv(iv),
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
        callerRandom: rA,
        sessionKey: session,
        callId: callId,
        fromUserId: a,
        toUserId: b,
        now: at ?? now,
        fixedIv: FixedIv(iv),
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
        ('sas', CallSignalType.sas, a, b, 0),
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
      expect(hex(commitment), vectors['commit']);
      final opened = await decryptCallOffer(
        ciphertext: offer,
        sessionKey: session,
        expectedCallId: callId,
        expectedFromUserId: a,
        expectedToUserId: b,
        now: now,
      );
      expect(opened.sasCommitment, commitment);
    });

    test('answer 双向一致', () async {
      expect(
          await encryptCallAnswer(
            sdp: sdpB,
            offerCiphertext: offer,
            calleeRandom: rB,
            sessionKey: session,
            callId: callId,
            fromUserId: b,
            toUserId: a,
            now: now,
            fixedIv: FixedIv(iv),
          ),
          answer);
      expect(await openAnswer(answer), sdpB);
      final opened = await decryptCallAnswer(
        ciphertext: answer,
        sentOfferCiphertext: offer,
        sessionKey: session,
        expectedCallId: callId,
        expectedFromUserId: b,
        expectedToUserId: a,
      );
      expect(opened.calleeRandom, rB);
    });

    test('视频通话的 offer、answer 与 Python 向量一致，语音向量不变', () async {
      Future<DecryptedCallOffer> open(String content) => decryptCallOffer(
            ciphertext: content,
            sessionKey: session,
            expectedCallId: callId,
            expectedFromUserId: a,
            expectedToUserId: b,
            now: now,
          );
      final video = vector('offerVideo')['content'] as String;
      expect(
          await encryptCallOffer(
            sdp: sdpA,
            callerRandom: rA,
            sessionKey: session,
            callId: callId,
            fromUserId: a,
            toUserId: b,
            media: CallMedia.video,
            now: now,
            fixedIv: FixedIv(iv),
          ),
          video);
      expect((await open(video)).media, CallMedia.video);
      expect((await open(offer)).media, CallMedia.voice);

      Future<DecryptedCallAnswer> openVideo(String content) =>
          decryptCallAnswer(
            ciphertext: content,
            sentOfferCiphertext: offer,
            sessionKey: session,
            expectedCallId: callId,
            expectedFromUserId: b,
            expectedToUserId: a,
          );
      final videoAnswer = vector('answerVideo')['content'] as String;
      expect(
          await encryptCallAnswer(
            sdp: sdpB,
            offerCiphertext: offer,
            calleeRandom: rB,
            sessionKey: session,
            callId: callId,
            fromUserId: b,
            toUserId: a,
            supportsVideo: true,
            now: now,
            fixedIv: FixedIv(iv),
          ),
          videoAnswer);
      expect((await openVideo(videoAnswer)).supportsVideo, isTrue);
      expect((await openVideo(answer)).supportsVideo, isFalse);
    });

    test('call_sas 双向一致', () async {
      expect(await sealSas(), sas);
      expect(await openSas(sas), rA);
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
            fixedIv: FixedIv(iv),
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
    late String sealedOffer, sealedAnswer, sealedIce, sealedSas;
    setUpAll(() async {
      sealedOffer = await sealOffer();
      sealedAnswer = await encryptCallAnswer(
        sdp: sdpB,
        offerCiphertext: offer,
        calleeRandom: rB,
        sessionKey: session,
        callId: callId,
        fromUserId: b,
        toUserId: a,
        now: now,
      );
      sealedIce = await sealIce(7);
      sealedSas = await sealSas();
      expect(await openSas(sealedSas), rA);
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
    cases.addAll({
      'call_sas 的 call_id': () => openSas(sealedSas, id: otherCallId),
      'call_sas 的方向（反射）': () => openSas(sealedSas, from: b, to: a),
      'call_sas 的密文': () =>
          openSas(editEnvelope(sealedSas, (j) => flipByte(j, 'ct', 0))),
      '信令类型：offer 当 call_sas': () => openSas(sealedOffer),
    });
    cases.forEach((name, run) {
      test('$name：认证失败', () => expectLater(run, authFailed));
    });

    test('answer 必须对应自己发出的 offer', () async {
      final other = await sealOffer(at: now.add(const Duration(seconds: 1)));
      await expectLater(
          () => openAnswer(answer, sentOffer: other), mismatch('offer_sha256'));
    });

    test('offer 哈希覆盖 iv、ts 和 ct', () {
      final base = hex(callOfferHash(offer));
      for (final edit in <void Function(Map<String, dynamic>)>[
        (j) => flipByte(j, 'iv', 0),
        (j) => j['ts'] = ts + 1,
        (j) => flipByte(j, 'ct', 0),
        (j) => flipByte(j, 'ct', -1),
      ]) {
        expect(hex(callOfferHash(editEnvelope(offer, edit))), isNot(base));
      }
    });

    test('call_sas 与承诺不符', () async {
      await expectLater(
          () => openSas(sas,
              commit: callSasCommitment(callId: callId, callerRandom: rB)),
          mismatch('sas_commit'));
      final other = await sealSas(random: rB);
      await expectLater(() => openSas(other), mismatch('sas_commit'));
    });

    test('随机数长度不对、信令太长', () async {
      final invalid = throwsType<E2eeInvalidInputException>();
      await expectLater(() => sealSas(random: Uint8List(31)), invalid);
      await expectLater(
          () => encryptCallIce(
                candidate: CallIceCandidate(candidate: 'x' * 0x10000),
                seq: 1,
                sessionKey: session,
                callId: callId,
                fromUserId: a,
                toUserId: b,
              ),
          invalid);
      await expectLater(
          () => openOffer(editEnvelope(
              offer, (j) => j['ct'] = base64Encode(Uint8List(0x10000)))),
          malformedType);
    });

    test('seq 与类型不符', () async {
      await expectLater(
          () => openOffer(editEnvelope(offer, (j) => j['seq'] = 1)),
          mismatch('seq'));
      await expectLater(
          () => openAnswer(editEnvelope(answer, (j) => j['seq'] = 1)),
          mismatch('seq'));
      await expectLater(() => openSas(editEnvelope(sas, (j) => j['seq'] = 1)),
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
    test('正好 5 分钟接受，多 1 毫秒拒绝，早和晚抛不同的异常', () async {
      expect(await openOffer(offer, at: now.add(limit)), sdpA);
      expect(await openOffer(offer, at: now.subtract(limit)), sdpA);
      await expectLater(() => openOffer(offer, at: now.add(limit + ms)),
          throwsType<E2eeOfferExpiredException>());
      await expectLater(() => openOffer(offer, at: now.subtract(limit + ms)),
          throwsType<E2eeOfferFromFutureException>());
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
      ('call_sas', sas, openSas),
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
          fixedIv: FixedIv(iv),
          plaintext: utf8.encode(plaintext),
        );
        return encodeEnvelope({
          'v': 1,
          'iv': base64Encode(iv),
          'ct': base64Encode(ct.ciphertext),
          'ts': ts,
          'seq': seq,
        });
      }

      final noLeak = throwsA(isA<E2eeMalformedException>()
          .having((e) => e.toString(), 'toString', isNot(contains('SECRET'))));
      for (final bad in [
        'SECRET',
        '[]',
        '{}',
        '{"sdp":1}',
        '{"sdp":"SECRET"}',
        '{"sdp":"SECRET","sas_commit":"AAAA"}',
      ]) {
        final content = await sealed(CallSignalType.offer, bad);
        await expectLater(() => openOffer(content), noLeak);
      }
      String offerWith(Object? media) => jsonEncode({
            'sdp': 'SECRET',
            'sas_commit': base64Encode(commitment),
            'media': media,
          });
      for (final bad in [1, true, null, ['video'], <String, Object?>{}]) {
        final content = await sealed(CallSignalType.offer, offerWith(bad));
        await expectLater(() => openOffer(content), noLeak, reason: '$bad');
      }
      // 不认识的类型按语音，不拒绝
      final unknown = await decryptCallOffer(
        ciphertext: await sealed(CallSignalType.offer, offerWith('hologram')),
        sessionKey: session,
        expectedCallId: callId,
        expectedFromUserId: a,
        expectedToUserId: b,
        now: now,
      );
      expect(unknown.media, CallMedia.voice);
      String answerWith(Object? video) => jsonEncode({
            'sdp': 'SECRET',
            'offer_sha256': base64Encode(callOfferHash(offer)),
            'sas_random': base64Encode(rB),
            'video': video,
          });
      for (final bad in ['true', 1, null, [true]]) {
        final content = await sealed(CallSignalType.answer, answerWith(bad));
        await expectLater(() => openAnswer(content, from: a, to: b), noLeak,
            reason: '$bad');
      }
      expect(
          await openAnswer(
              await sealed(CallSignalType.answer, answerWith(false)),
              from: a,
              to: b),
          'SECRET');
      for (final bad in [
        '{"sdp":"SECRET"}',
        '{"sdp":"SECRET","offer_sha256":"AAAA"}',
        jsonEncode({
          'sdp': 'SECRET',
          'offer_sha256': base64Encode(callOfferHash(offer)),
          'sas_random': 'AAAA',
        }),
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
      for (final bad in ['{}', '{"sas_random":"AAAA"}']) {
        final content = await sealed(CallSignalType.sas, bad);
        await expectLater(() => openSas(content), noLeak);
      }
    });
  });

  group('DTLS 指纹', () {
    final hexA = List.generate(32, (i) => 'A$i'.padRight(2, '0')).map((e) {
      return e.substring(0, 2);
    }).join(':');
    final rejected = throwsType<E2eeDtlsFingerprintException>();

    test('会话级和媒体段都收集，规范化后去重', () {
      expect(
          parseDtlsFingerprint('a=fingerprint:SHA-256 $hexA\n'
              'm=audio 9\r\n'
              'a=fingerprint:sha-256 ${hexA.toLowerCase()}\r\n'),
          'sha-256 $hexA');
    });

    for (final (name, sdp) in [
      ('没有指纹', 'v=0\r\nm=audio 9\r\n'),
      ('空 SDP', ''),
      (
        '两条不同的指纹',
        'a=fingerprint:sha-256 $hexA\r\nm=audio 9\r\n'
            'a=fingerprint:sha-256 ${hexA.replaceFirst('A0', 'A1')}\r\n'
      ),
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
      test('拒绝：$name', () => expect(() => parseDtlsFingerprint(sdp), rejected));
    }
  });

  group('全部媒体在同一个 BUNDLE 里', () {
    // 按 libwebrtc 的写法手工拼的，不是真机样本
    final print = List.filled(32, 'AB').join(':');
    String videoSdp({
      String bundle = 'a=group:BUNDLE 0 1 2\r\n',
      String videoPort = '9',
      String videoMid = 'a=mid:1\r\n',
      String videoExtra = '',
      String? videoPrint,
    }) =>
        'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n$bundle'
        'm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=mid:0\r\n'
        'a=extmap:4 urn:ietf:params:rtp-hdrext:sdes:mid\r\n'
        'a=fingerprint:sha-256 $print\r\n'
        'm=video $videoPort UDP/TLS/RTP/SAVPF 96\r\n$videoMid$videoExtra'
        'a=fingerprint:sha-256 ${videoPrint ?? print}\r\n'
        'm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=mid:2\r\n'
        'a=fingerprint:sha-256 $print\r\n';

    test('三段同一条连接：通过，指纹仍是一条', () {
      requireSingleBundle(videoSdp());
      requireSingleBundle(videoSdp().replaceAll('\r\n', '\n'));
      expect(parseDtlsFingerprint(videoSdp()), 'sha-256 $print');
      requireSingleBundle(bundledSdp(sdpA));
    });

    test('视频段的指纹和别的段不同：拒绝', () {
      expect(
          () => parseDtlsFingerprint(
              videoSdp(videoPrint: print.replaceFirst('AB', 'AC'))),
          throwsType<E2eeDtlsFingerprintException>());
    });

    test('被拒绝的段（端口 0）不在 BUNDLE 里：通过', () {
      requireSingleBundle(
          videoSdp(bundle: 'a=group:BUNDLE 0 2\r\n', videoPort: '0'));
    });

    for (final (name, sdp) in [
      ('没有 BUNDLE 行', videoSdp(bundle: '')),
      ('BUNDLE 漏掉一个 mid', videoSdp(bundle: 'a=group:BUNDLE 0 2\r\n')),
      (
        '两行 BUNDLE',
        videoSdp(bundle: 'a=group:BUNDLE 0 2\r\na=group:BUNDLE 0 1 2\r\n')
      ),
      (
        'BUNDLE 写在媒体段里',
        videoSdp(bundle: '', videoExtra: 'a=group:BUNDLE 0 1 2\r\n')
      ),
      ('BUNDLE 行写法不对', videoSdp(bundle: 'a=group:bundle 0 1 2\r\n')),
      ('启用的段没有 mid', videoSdp(videoMid: '')),
      ('两个段的 mid 相同', videoSdp(videoMid: 'a=mid:0\r\n')),
      ('一个段有两个 mid', videoSdp(videoMid: 'a=mid:1\r\na=mid:9\r\n')),
      (
        '端口 0 但标了 bundle-only，不在 BUNDLE 里',
        videoSdp(
            bundle: 'a=group:BUNDLE 0 2\r\n',
            videoPort: '0',
            videoExtra: 'a=bundle-only\r\n')
      ),
      for (final bad in [
        'a=bundle-only:x',
        'a=bundle-only x',
        'a=bundle-only ',
        ' a=bundle-only',
        'A=Bundle-Only',
      ])
        ('写法不对的「$bad」', videoSdp(videoPort: '0', videoExtra: '$bad\r\n')),
      ('没有媒体段', 'v=0\r\na=group:BUNDLE 0\r\n'),
      ('媒体段写法不对', videoSdp(videoPort: 'x')),
      ('空 SDP', ''),
    ]) {
      test(
          '拒绝：$name',
          () => expect(() => requireSingleBundle(sdp),
              throwsType<E2eeDtlsFingerprintException>()));
    }

    // flutter_webrtc 0.12.11 在安卓模拟器、iOS 模拟器、Mac 上按 3.2 建连接后
    // createOffer / createAnswer 的原文，指纹、ICE 口令和随机标识换成了假值
    final samples = jsonDecode(
            File('test/e2ee/call_sdp_samples.json').readAsStringSync())
        as Map<String, dynamic>;
    for (final platform in ['android', 'ios', 'macos']) {
      for (final kind in ['offer', 'answer']) {
        final sdp = (samples[platform] as Map)[kind] as String;
        test('真实样本 $platform $kind：通过，漏掉视频段就拒绝', () {
          expect('m='.allMatches(sdp), hasLength(greaterThanOrEqualTo(3)));
          expect(sdp, contains('m=video 9 '));
          expect(sdp, contains('webrtc-datachannel'));
          expect(utf8.encode(sdp).length, inInclusiveRange(3000, 6 * 1024));
          expect(parseDtlsFingerprint(sdp), startsWith('sha-256 '));
          requireSingleBundle(sdp);
          expect(
              () => requireSingleBundle(
                  sdp.replaceFirst('a=group:BUNDLE 0 1 2', 'a=group:BUNDLE 0 2')),
              throwsType<E2eeDtlsFingerprintException>());
        });
      }
    }

    test('真实样本 ios 收集完候选后的 offer：候选不影响检查', () {
      final sdp = (samples['ios'] as Map)['offer_gathered'] as String;
      expect(sdp, contains('a=candidate:'));
      expect(utf8.encode(sdp).length, inInclusiveRange(3000, 6 * 1024));
      requireSingleBundle(sdp);
      expect(parseDtlsFingerprint(sdp), startsWith('sha-256 '));
    });

    test('max-bundle 的另一种写法：后面的段端口 0 加 bundle-only，也通过', () {
      // 这三端没有这样写，按 RFC 8843 由真实样本改成
      final sdp = ((samples['android'] as Map)['offer'] as String)
          .replaceFirst('m=video 9 ', 'm=video 0 ')
          .replaceFirst('m=application 9 ', 'm=application 0 ')
          .replaceFirst('a=mid:1\r\n', 'a=mid:1\r\na=bundle-only\r\n')
          .replaceFirst('a=mid:2\r\n', 'a=mid:2\r\na=bundle-only\r\n');
      expect('a=bundle-only'.allMatches(sdp), hasLength(2));
      requireSingleBundle(sdp);
      expect(parseDtlsFingerprint(sdp), startsWith('sha-256 '));
      expect(
          () => requireSingleBundle(
              sdp.replaceFirst('a=group:BUNDLE 0 1 2', 'a=group:BUNDLE 0 2')),
          throwsType<E2eeDtlsFingerprintException>());
    });

    test('40 KB 的 SDP 加密后不超过上限，能原样解开', () async {
      final padding = StringBuffer();
      while (padding.length < 40 * 1024) {
        padding.write('a=rtpmap:96 VP8/90000\r\n');
      }
      final big = videoSdp(videoExtra: '$padding');
      final content = await encryptCallOffer(
        sdp: big,
        callerRandom: rA,
        sessionKey: session,
        callId: callId,
        fromUserId: a,
        toUserId: b,
        media: CallMedia.video,
        now: now,
      );
      expect(await openOffer(content), big);
    });
  });

  group('通话校验码', () {
    Uint8List digest({
      Uint8List? key,
      String? id,
      String? caller,
      String? callee,
      Uint8List? callerRandom,
      Uint8List? calleeRandom,
    }) =>
        callSasDigest(
          sessionKey: key ?? session,
          callId: id ?? callId,
          callerSdp: caller ?? sdpA,
          calleeSdp: callee ?? sdpB,
          callerRandom: callerRandom ?? rA,
          calleeRandom: calleeRandom ?? rB,
        );

    test('与 Python 向量一致', () {
      expect(hex(digest()), vectors['sasDigest']);
      expect(
          callSasEmoji(
            sessionKey: session,
            callId: callId,
            callerSdp: sdpA,
            calleeSdp: sdpB,
            callerRandom: rA,
            calleeRandom: rB,
          ),
          [for (final i in vectors['sasIndexes'] as List) kSasEmoji[i as int]]);
    });

    test('任何一项输入变化，或主叫被叫对调，结果都变', () {
      final mitm = sdpB.replaceFirst('01:02', '01:03');
      expect(mitm, isNot(sdpB));
      final all = {
        hex(digest()),
        hex(digest(key: vectorBytes('group'))),
        hex(digest(id: otherCallId)),
        hex(digest(caller: mitm)),
        hex(digest(callee: mitm)),
        hex(digest(callerRandom: rB)),
        hex(digest(calleeRandom: rA)),
        hex(digest(caller: sdpB, callee: sdpA)),
        hex(digest(callerRandom: rB, calleeRandom: rA)),
      };
      expect(all, hasLength(9));
    });

    test('任何一方没有指纹都拒绝', () {
      final rejected = throwsType<E2eeDtlsFingerprintException>();
      expect(() => digest(caller: 'v=0'), rejected);
      expect(() => digest(callee: 'v=0'), rejected);
    });

    // 双方公钥都被换掉：A 与 M 用 keyAM，M 与 B 用 keyMB，M 分别与两边通话。
    // 真实校验码是 6 个 emoji（约 39 位），这里只比前 2 个（9216 种），让穷举能在
    // 测试里跑完；要证明的是「能不能反复试算」，与位数无关。
    test('中间人：没有承诺能凑出相同校验码，有承诺就凑不出', () async {
      final keyAM = vectorBytes('session');
      final keyMB = vectorBytes('group');
      final sdpM = sdpB.replaceFirst('01:02', '77:77');
      List<String> show(Uint8List digest) =>
          sasEmojiFromDigest(digest, count: 2);

      // A 这一侧已经定下来，M 知道 A 会显示什么
      final shownToA = show(digest(key: keyAM, callee: sdpM));

      // M 先给 B 发 offer，里面是对 rM 的承诺
      final rM = Uint8List(32);
      final offerToB = await encryptCallOffer(
        sdp: sdpM,
        callerRandom: rM,
        sessionKey: keyMB,
        callId: callId,
        fromUserId: a,
        toUserId: b,
        now: now,
      );
      final received = await decryptCallOffer(
        ciphertext: offerToB,
        sessionKey: keyMB,
        expectedCallId: callId,
        expectedFromUserId: a,
        expectedToUserId: b,
        now: now,
      );

      // B 回了 rB 之后，M 在本机换着 rM 试，直到 B 会显示和 A 一样的 emoji
      List<String> shownToB(Uint8List random) =>
          show(digest(key: keyMB, caller: sdpM, callerRandom: random));
      final forged = Uint8List(32);
      var tries = 0;
      do {
        tries++;
        ByteData.sublistView(forged).setUint32(0, tries);
      } while (tries < 500000 && !listEquals(shownToB(forged), shownToA));
      // 没有承诺：B 直接用收到的随机数，两边显示相同，攻击成立
      expect(shownToB(forged), shownToA);

      Future<Uint8List> reveal(Uint8List random) async => decryptCallSas(
            ciphertext: await encryptCallSas(
              callerRandom: random,
              sessionKey: keyMB,
              callId: callId,
              fromUserId: a,
              toUserId: b,
              now: now,
            ),
            sasCommitment: received.sasCommitment,
            sessionKey: keyMB,
            expectedCallId: callId,
            expectedFromUserId: a,
            expectedToUserId: b,
          );
      // 有承诺：凑出来的随机数对不上承诺；只能揭示原来的，两边显示不同
      await expectLater(() => reveal(forged), mismatch('sas_commit'));
      expect(shownToB(await reveal(rM)), isNot(shownToA));
    });
  });

  test('call_id 是 32 位小写十六进制，每次不同', () {
    expect(newCallId(), matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(newCallId(), isNot(newCallId()));
    expect(newCallSasRandom(), hasLength(32));
    expect(newCallSasRandom(), isNot(newCallSasRandom()));
  });
}
