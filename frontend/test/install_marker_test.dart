// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 设备号跟着系统备份到了另一台手机（iOS 钥匙串标记）。
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const idA = '0123456789abcdef0123456789abcdef';
  late Box settings;
  late Box user;
  final keychain = <String, String>{};
  final calls = <String>[];
  var readFails = false;
  var writeFails = false;
  var hangs = false;

  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('bat_talk_marker');
    Hive.init(dir.path);
    settings = await Hive.openBox(AppConfig.settingsBox);
    user = await Hive.openBox(AppConfig.userBox);
    await Hive.openBox(AppConfig.keysBox);
    await Hive.openBox(AppConfig.sessionsBox);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (hangs) await Future<void>.delayed(const Duration(seconds: 5));
      final args = call.arguments as Map;
      switch (call.method) {
        case 'read':
          if (readFails) throw PlatformException(code: 'locked');
          return keychain[args['key']];
        case 'write':
          if (writeFails) throw PlatformException(code: 'locked');
          keychain[args['key'] as String] = args['value'] as String;
      }
      return null;
    });
  });

  void restartApp() => DeviceIdentity.debugResetVerified();

  setUp(() async {
    keychain.clear();
    calls.clear();
    readFails = writeFails = hangs = false;
    await settings.clear();
    await user.clear();
    DeviceIdentity.debugDeviceType = 'ios';
    restartApp();
  });
  tearDown(() => DeviceIdentity.debugDeviceType = null);

  Future<void> loginWith(String deviceId) => AuthSession.save(
        token: 'token-0123456789-0123456789',
        refreshToken: 'r',
        deviceId: deviceId,
        authState: AuthSession.stateFull,
        extra: {'user_id': 42},
      );

  /// 手机 A 正常用过，设备号和标记已绑定，已登录
  Future<void> usedOnPhoneA() async {
    await settings.put(DeviceIdentity.installIdKey, idA);
    expect(await DeviceIdentity.installId(), idA);
    expect(keychain.values, [idA]);
    await loginWith(idA);
    restartApp();
  }

  test('首次安装：生成并写标记；重启后不变，每次启动只查一次钥匙串', () async {
    final id = await DeviceIdentity.installId();
    expect(keychain.values, [id]);
    restartApp();
    calls.clear();
    expect(await DeviceIdentity.installId(), id);
    expect(await DeviceIdentity.installId(), id);
    expect(calls, ['read']);
  });

  test('升级上来第一次没有标记：直接写入，设备号和登录态不变', () async {
    await usedOnPhoneA();
    expect(await DeviceIdentity.installId(), idA);
    expect(AuthSession.token, isNotEmpty);
  });

  test('备份恢复到另一台手机（没有标记）：换新号，清掉原手机的登录态', () async {
    await usedOnPhoneA();
    keychain.clear();
    final id = await DeviceIdentity.installId();
    expect(id, isNot(idA));
    expect(id, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(keychain.values, [id]);
    expect(AuthSession.token, isEmpty);
    // 重新登录后稳定
    await loginWith(id);
    restartApp();
    expect(await DeviceIdentity.installId(), id);
    expect(AuthSession.token, isNotEmpty);
  });

  test('另一台手机以前装过（标记不同）：同样换新号', () async {
    await usedOnPhoneA();
    keychain.updateAll((_, __) => 'f' * 32);
    expect(await DeviceIdentity.installId(), isNot(anyOf(idA, 'f' * 32)));
    expect(AuthSession.token, isEmpty);
  });

  test('卸载重装（标记还在、本机没有设备号）：换新号', () async {
    await usedOnPhoneA();
    await settings.clear();
    final id = await DeviceIdentity.installId();
    expect(id, isNot(idA));
    expect(keychain.values, [id]);
  });

  test('钥匙串读不到：不当作标记缺失，沿用原号，登录态不动', () async {
    await usedOnPhoneA();
    readFails = true;
    expect(await DeviceIdentity.installId(), idA);
    expect(AuthSession.token, isNotEmpty);
    readFails = false;
    expect(await DeviceIdentity.installId(), idA);
  });

  test('钥匙串锁定、插件把读取失败报成没有：写不进去就沿用原号', () async {
    await usedOnPhoneA();
    final saved = {...keychain};
    keychain.clear();
    writeFails = true;
    expect(await DeviceIdentity.installId(), idA);
    expect(AuthSession.token, isNotEmpty);
    keychain.addAll(saved);
    writeFails = false;
    expect(await DeviceIdentity.installId(), idA);
  });

  test('钥匙串一直不可用或没有响应：照样给出设备号，恢复后补写标记', () async {
    readFails = writeFails = true;
    final id = await DeviceIdentity.installId();
    restartApp();
    expect(await DeviceIdentity.installId(), id);
    readFails = writeFails = false;
    hangs = true;
    final watch = Stopwatch()..start();
    expect((await DeviceIdentity.requestFields())['device_id'], id);
    expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
    hangs = false;
    await loginWith(id);
    expect(await DeviceIdentity.installId(), id);
    expect(keychain.values, [id]);
    expect(AuthSession.token, isNotEmpty);
  });

  test('安卓不用钥匙串', () async {
    DeviceIdentity.debugDeviceType = 'android';
    await DeviceIdentity.installId();
    expect(calls, isEmpty);
  });

  test('冷启动的闸门会核对：备份带来的登录态不放行', () async {
    await usedOnPhoneA();
    keychain.clear();
    final signal = SignalProtocolService();
    await signal.initialize(userId: 42, deviceId: AppConfig.defaultDeviceId);
    await signal.generateIdentityKey(
        userId: 42, expectedFingerprint: '', reset: false);
    await expectLater(IdentityKeyGate().onColdStart(),
        throwsA(isA<IdentityAccountChangedException>()));
    expect(AuthSession.token, isEmpty);
    expect(signal.hasIdentityKey(), isTrue, reason: '密钥不动，重新登录后走挑战');
  });
}
