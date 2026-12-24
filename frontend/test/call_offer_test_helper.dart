// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/e2ee/call_signal_codec.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';
import 'e2ee/e2ee_test_helpers.dart';

/// 打给本机的那个人：本机已记录他的公钥，发来的 offer 是真的密文。
class TestCaller {
  TestCaller._(this.userId, this.myUserId, this._me, this._peer);

  final int userId;
  final int myUserId;
  final Person _me, _peer;

  /// 登录 [myUserId] 并记下 [userId] 的公钥。keysBox、sessionsBox 要先打开。
  static Future<TestCaller> setUp({int userId = 1, int myUserId = 2}) async {
    final me = await Person.create(), peer = await Person.create();
    await Hive.box(AppConfig.keysBox)
        .put('${prefixOf(myUserId)}local_keypair', await me.storedJson());
    await SignalProtocolService()
        .initialize(userId: myUserId, deviceId: AppConfig.defaultDeviceId);
    final contacts = SignalProtocolService().contactKeys;
    final original = contacts.source;
    contacts.source = FakeKeySource()..current[userId] = peer.key.base64;
    addTearDown(() => contacts.source = original);
    await contacts.refresh(userId);
    return TestCaller._(userId, myUserId, me, peer);
  }

  Future<String> offer(String callId) async => encryptCallOffer(
        sdp: bundledSdp(vectors['sdpA'] as String),
        callerRandom: newCallSasRandom(),
        sessionKey: await _peer.sessionWith(_me.key),
        callId: callId,
        fromUserId: userId,
        toUserId: myUserId,
        media: CallMedia.voice,
      );
}

/// 给用例里好认的名字配一个合法的通话号，同名得到同一个。
String callIdOf(String name) => hex([
      for (var i = 0; i < 4; i++) ...[
        for (var s = 24; s >= 0; s -= 8) (Object.hash(name, i) >> s) & 0xff
      ]
    ]);
