// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

import 'package:bat_talk/services/e2ee/call_signal_codec.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:flutter_test/flutter_test.dart';

import 'e2ee_test_helpers.dart';

void main() {
  final key = vectorBytes('session');
  final a = vectors['A'] as int;
  final b = vectors['B'] as int;
  final sdpA = bundledSdp(vectors['sdpA'] as String);
  final sdpB = bundledSdp(vectors['sdpB'] as String);
  final badState = throwsType<E2eeCallStateException>();
  final badSdp = throwsType<E2eeDtlsFingerprintException>();
  final authFailed = throwsType<E2eeAuthenticationException>();

  CallerCallSession newCaller() =>
      CallerCallSession(sessionKey: key, callerUserId: a, calleeUserId: b);
  Future<CalleeCallSession> receive(CallerCallSession caller, String offer,
          {DateTime? now}) =>
      CalleeCallSession.receiveOffer(
        ciphertext: offer,
        sessionKey: key,
        callId: caller.callId,
        callerUserId: a,
        calleeUserId: b,
        now: now,
      );

  late CallerCallSession caller;
  late CalleeCallSession callee;
  late String offer;
  late String answer;
  setUp(() async {
    caller = newCaller();
    offer = await caller.createOffer(sdpA);
    callee = await receive(caller, offer);
    answer = await callee.createAnswer(sdpB);
  });

  /// 同一个被叫对同一个 offer 的另一条有效 answer，rB 不同。
  Future<String> anotherAnswer() async =>
      (await receive(caller, offer)).createAnswer(sdpB);

  test('完整流程：双方 emoji 相同，且等于按定义直接计算的结果', () async {
    expect(callee.callerSdp, sdpA);
    expect(await caller.acceptAnswer(answer), sdpB);
    final reveal = await caller.createSasReveal();
    await callee.acceptSas(reveal);
    expect(callee.emoji, caller.emoji);
    expect(caller.emoji, hasLength(6));

    final opened = await decryptCallOffer(
      ciphertext: offer,
      sessionKey: key,
      expectedCallId: caller.callId,
      expectedFromUserId: a,
      expectedToUserId: b,
    );
    final rA = await decryptCallSas(
      ciphertext: reveal,
      sasCommitment: opened.sasCommitment,
      sessionKey: key,
      expectedCallId: caller.callId,
      expectedFromUserId: a,
      expectedToUserId: b,
    );
    final rB = (await decryptCallAnswer(
      ciphertext: answer,
      sentOfferCiphertext: offer,
      sessionKey: key,
      expectedCallId: caller.callId,
      expectedFromUserId: b,
      expectedToUserId: a,
    ))
        .calleeRandom;
    expect(
        caller.emoji,
        callSasEmoji(
          sessionKey: key,
          callId: caller.callId,
          callerSdp: sdpA,
          calleeSdp: sdpB,
          callerRandom: rA,
          calleeRandom: rB,
        ));
  });

  test('每通电话的 call_id、rA 和 rB 都不同', () async {
    Future<List<String>> secrets() async {
      final c = newCaller();
      final sentOffer = await c.createOffer(sdpA);
      final content = await (await receive(c, sentOffer)).createAnswer(sdpB);
      await c.acceptAnswer(content);
      final opened = await decryptCallOffer(
        ciphertext: sentOffer,
        sessionKey: key,
        expectedCallId: c.callId,
        expectedFromUserId: a,
        expectedToUserId: b,
      );
      final rA = await decryptCallSas(
        ciphertext: await c.createSasReveal(),
        sasCommitment: opened.sasCommitment,
        sessionKey: key,
        expectedCallId: c.callId,
        expectedFromUserId: a,
        expectedToUserId: b,
      );
      final rB = (await decryptCallAnswer(
        ciphertext: content,
        sentOfferCiphertext: sentOffer,
        sessionKey: key,
        expectedCallId: c.callId,
        expectedFromUserId: b,
        expectedToUserId: a,
      ))
          .calleeRandom;
      return [c.callId, hex(rA), hex(rB)];
    }

    expect({...await secrets(), ...await secrets()}, hasLength(6));
  });

  group('视频字段', () {
    test('offer 的 media 和 answer 的 video 带到对方', () async {
      expect(callee.media, CallMedia.voice);
      await caller.acceptAnswer(answer);
      expect(caller.peerSupportsVideo, isFalse);

      final c = newCaller();
      final sent = await c.createOffer(sdpA, media: CallMedia.video);
      final d = await receive(c, sent);
      expect(d.media, CallMedia.video);
      final content = await d.createAnswer(sdpB, supportsVideo: true);
      expect(c.peerSupportsVideo, isFalse);
      await c.acceptAnswer(content);
      expect(c.peerSupportsVideo, isTrue);
    });

    test('被拒的第二条 answer 改不了 peerSupportsVideo', () async {
      await caller.acceptAnswer(answer);
      final other =
          await (await receive(caller, offer)).createAnswer(sdpB, supportsVideo: true);
      await expectLater(() => caller.acceptAnswer(other), badState);
      expect(caller.peerSupportsVideo, isFalse);
    });
  });

  group('双方的 SDP 都要在同一个 BUNDLE 里', () {
    final noBundleA = vectors['sdpA'] as String;
    final noBundleB = vectors['sdpB'] as String;

    test('本端 offer、本端 answer', () async {
      await expectLater(() => newCaller().createOffer(noBundleA), badSdp);
      final fresh = await receive(caller, offer);
      await expectLater(() => fresh.createAnswer(noBundleB), badSdp);
    });

    test('对端 offer', () async {
      final bad = await encryptCallOffer(
        sdp: noBundleA,
        callerRandom: newCallSasRandom(),
        sessionKey: key,
        callId: caller.callId,
        fromUserId: a,
        toUserId: b,
      );
      await expectLater(() => receive(caller, bad), badSdp);
    });

    test('对端 answer：拒绝，不解锁揭示', () async {
      final bad = await encryptCallAnswer(
        sdp: noBundleB,
        offerCiphertext: offer,
        calleeRandom: newCallSasRandom(),
        sessionKey: key,
        callId: caller.callId,
        fromUserId: b,
        toUserId: a,
      );
      await expectLater(() => caller.acceptAnswer(bad), badSdp);
      await expectLater(() => caller.createSasReveal(), badState);
    });
  });

  group('主叫', () {
    test('接受 answer 之前取不到揭示和 emoji', () async {
      await expectLater(() => caller.createSasReveal(), badState);
      expect(() => caller.emoji, badState);
    });

    test('第二次接受 answer 被拒，emoji 不变', () async {
      await caller.acceptAnswer(answer);
      final shown = caller.emoji;
      await expectLater(() => caller.acceptAnswer(answer), badState);
      final other = await anotherAnswer();
      await expectLater(() => caller.acceptAnswer(other), badState);
      expect(caller.emoji, shown);
    });

    test('两条有效 answer 并发到达，只有一条成功', () async {
      final other = await anotherAnswer();
      final results = await Future.wait([
        for (final content in [answer, other])
          caller
              .acceptAnswer(content)
              .then<Object>((sdp) => sdp, onError: (Object e) => e),
      ]);
      expect(results.whereType<String>(), hasLength(1));
      expect(results.whereType<E2eeCallStateException>(), hasLength(1));
    });

    test('无效的 answer 不占用机会，也不解锁揭示', () async {
      final tampered = editEnvelope(answer, (j) => flipByte(j, 'ct', 0));
      await expectLater(() => caller.acceptAnswer(tampered), authFailed);
      await expectLater(() => caller.acceptAnswer('***'),
          throwsType<E2eeMalformedException>());
      await expectLater(() => caller.createSasReveal(), badState);
      expect(() => caller.emoji, badState);
      expect(await caller.acceptAnswer(answer), sdpB);
    });

    test('answer 的 SDP 指纹不可用：拒绝，不解锁揭示', () async {
      final bad = await encryptCallAnswer(
        sdp: 'v=0',
        offerCiphertext: offer,
        calleeRandom: newCallSasRandom(),
        sessionKey: key,
        callId: caller.callId,
        fromUserId: b,
        toUserId: a,
      );
      await expectLater(() => caller.acceptAnswer(bad), badSdp);
      await expectLater(() => caller.createSasReveal(), badState);
    });

    test('offer 只能生成一次，并发也一样；没有 offer 时不能接受 answer', () async {
      await expectLater(() => caller.createOffer(sdpA), badState);
      final fresh = newCaller();
      await expectLater(() => fresh.acceptAnswer(answer), badState);
      final first = fresh.createOffer(sdpA);
      await expectLater(() => fresh.createOffer(sdpA), badState);
      await first;
    });

    test('本端 SDP 指纹不可用、会话密钥长度不对', () async {
      await expectLater(() => newCaller().createOffer('v=0'), badSdp);
      expect(
          () => CallerCallSession(
              sessionKey: Uint8List(31), callerUserId: a, calleeUserId: b),
          throwsType<E2eeInvalidInputException>());
    });
  });

  group('被叫', () {
    late String reveal;
    setUp(() async {
      await caller.acceptAnswer(answer);
      reveal = await caller.createSasReveal();
    });

    test('核对 call_sas 之前取不到 emoji', () {
      expect(() => callee.emoji, badState);
    });

    test('call_sas 只接受一次，并发也只有一条成功', () async {
      final again = await caller.createSasReveal();
      final results = await Future.wait([
        for (final content in [reveal, again])
          callee
              .acceptSas(content)
              .then<Object>((_) => 'ok', onError: (Object e) => e),
      ]);
      expect(results.whereType<String>(), hasLength(1));
      expect(results.whereType<E2eeCallStateException>(), hasLength(1));
      await expectLater(() => callee.acceptSas(reveal), badState);
    });

    test('承诺不符：拒绝，仍取不到 emoji', () async {
      final forged = await encryptCallSas(
        callerRandom: newCallSasRandom(),
        sessionKey: key,
        callId: caller.callId,
        fromUserId: a,
        toUserId: b,
      );
      await expectLater(
          () => callee.acceptSas(forged),
          throwsA(isA<E2eeContextMismatchException>()
              .having((e) => e.field, 'field', 'sas_commit')));
      expect(() => callee.emoji, badState);
    });

    test('无效的 call_sas 不占用机会', () async {
      final tampered = editEnvelope(reveal, (j) => flipByte(j, 'ct', 0));
      await expectLater(() => callee.acceptSas(tampered), authFailed);
      await callee.acceptSas(reveal);
      expect(callee.emoji, caller.emoji);
    });

    test('还没生成 answer 时不接受 call_sas；answer 只能生成一次', () async {
      final fresh = await receive(caller, offer);
      await expectLater(() => fresh.acceptSas(reveal), badState);
      await expectLater(() => callee.createAnswer(sdpB), badState);
    });

    test('双方 SDP 指纹不可用都拒绝', () async {
      final fresh = await receive(caller, offer);
      await expectLater(() => fresh.createAnswer('v=0'), badSdp);
      final bad = await encryptCallOffer(
        sdp: 'v=0',
        callerRandom: newCallSasRandom(),
        sessionKey: key,
        callId: caller.callId,
        fromUserId: a,
        toUserId: b,
      );
      await expectLater(() => receive(caller, bad), badSdp);
    });

    test('offer 过期和时间超前抛不同的异常', () async {
      final now = DateTime.now();
      await expectLater(
          () =>
              receive(caller, offer, now: now.add(const Duration(minutes: 6))),
          throwsType<E2eeOfferExpiredException>());
      await expectLater(
          () => receive(caller, offer,
              now: now.subtract(const Duration(minutes: 6))),
          throwsType<E2eeOfferFromFutureException>());
    });
  });
}
