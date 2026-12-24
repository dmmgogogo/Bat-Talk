// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 通话信令守卫：除来电 offer 之外的信令必须属于当前这通通话才处理。
// 服务端对通话信令纯转发，没有这道守卫时任何人发一条 call_hangup 就能挂断别人的通话。
import 'package:flutter_test/flutter_test.dart';

import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/websocket_service.dart';

void main() {
  const peer = 200;
  const callId = '1700000000000-42';

  bool check(
    String type, {
    int? from,
    int? remote = peer,
    String? theirs,
    String? mine = callId,
  }) {
    return CallService.shouldHandleCallSignal(
      type: type,
      fromUserId: from,
      remoteUserId: remote,
      signalCallId: theirs,
      currentCallId: mine,
    );
  }

  // 除 offer 之外的七种通话信令
  const inCallTypes = [
    WsMessageType.callAnswer,
    WsMessageType.callIce,
    WsMessageType.callSas,
    WsMessageType.callHangup,
    WsMessageType.callRinging,
    WsMessageType.callBusy,
    WsMessageType.callReject,
  ];

  group('明确不匹配的信令要丢弃', () {
    test('发送方不是当前通话的对端：七种信令都丢弃', () {
      for (final type in inCallTypes) {
        expect(check(type, from: 999, theirs: callId), isFalse, reason: type);
        // 即使对方干脆不带 call_id，也不能放行
        expect(check(type, from: 999), isFalse, reason: type);
      }
    });

    test('本地没有通话（对端为空）时，别人发来的信令不属于任何通话', () {
      for (final type in inCallTypes) {
        expect(check(type, from: 999, remote: null, mine: null), isFalse,
            reason: type);
      }
    });

    test('没有发送方：除服务端会发的忙线 / 振铃外一律丢弃', () {
      for (final type in [
        WsMessageType.callAnswer,
        WsMessageType.callIce,
        WsMessageType.callSas,
        WsMessageType.callHangup,
        WsMessageType.callReject,
      ]) {
        expect(check(type), isFalse, reason: type);
      }
    });

    test('对端发来的是另一通通话的 call_id（上一通的残留信令）', () {
      expect(check(WsMessageType.callHangup, from: peer, theirs: 'other-call'),
          isFalse);
    });

    test('call_handled_elsewhere：发送方和 call_id 都必须对上，缺一侧也不行', () {
      const type = WsMessageType.callHandledElsewhere;
      expect(check(type, from: peer, theirs: callId), isTrue);
      expect(check(type, from: peer, theirs: 'other-call'), isFalse);
      expect(check(type, from: peer), isFalse);
      expect(check(type, from: peer, theirs: callId, mine: null), isFalse);
      expect(check(type, from: peer, mine: null), isFalse);
      expect(check(type, from: 999, theirs: callId), isFalse);
      expect(check(type, theirs: callId), isFalse);
    });

    test('服务端发来的忙线带了别的 call_id', () {
      expect(check(WsMessageType.callBusy, theirs: 'other-call'), isFalse);
    });
  });

  group('属于当前通话或无法判断的信令要放行', () {
    test('对端发来、call_id 一致：七种信令都放行', () {
      for (final type in inCallTypes) {
        expect(check(type, from: peer, theirs: callId), isTrue, reason: type);
      }
      // 两端的 call_id 前后带空白时按相同处理
      expect(check(WsMessageType.callAnswer, from: peer, theirs: ' $callId '),
          isTrue);
    });

    test('服务端自己发的忙线 / 振铃没有发送方，也没有 call_id', () {
      expect(check(WsMessageType.callBusy), isTrue);
      expect(check(WsMessageType.callRinging), isTrue);
    });

    test('对端回的忙线不带 call_id', () {
      expect(check(WsMessageType.callBusy, from: peer), isTrue);
      expect(check(WsMessageType.callBusy, from: peer, theirs: ''), isTrue);
    });

    test('旧版客户端：本地或对方有一侧没有 call_id', () {
      expect(
          check(WsMessageType.callHangup,
              from: peer, theirs: callId, mine: null),
          isTrue);
      expect(
          check(WsMessageType.callHangup,
              from: peer, theirs: null, mine: callId),
          isTrue);
    });
  });

  group('不归守卫管的消息', () {
    test('来电 offer 一律交给来电处理自己判断', () {
      expect(check(WsMessageType.callOffer, from: 999), isTrue);
      expect(check(WsMessageType.callOffer), isTrue);
    });

    test('非通话消息不受影响', () {
      expect(check(WsMessageType.message, from: 999), isTrue);
      expect(check(WsMessageType.online, from: 999), isTrue);
    });
  });
}
