// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/update/release_manifest.dart';
import 'package:bat_talk/services/update_service.dart';
import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

/// 固定向量：种子是字节 0 到 31，签名由下面这份清单的原始字节算出。
final _seed = List<int>.generate(32, (i) => i);
const _publicKey = 'A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg=';
const _signature =
    'ODfpzo4Trmgv+WwwFM1IcnvYAElpWnH7ZGWY+b6dClEhmKN0XtgtkJoK6GwN8yDmGAGnaB40gS8u6eIwyBotAQ==';
const _manifest = '{"schema":1,"issued_at":"2026-12-30T08:00:00Z","platforms":{'
    '"android":{"version":"1.10.0+20","file":"BatTalk-1.10.0-20.apk","size":61234567,'
    '"sha256":"00112233445566778899AABBCCDDEEFF00112233445566778899aabbccddeeff"},'
    '"macos":{"version":"1.10.0+20","file":"BatTalk-1.10.0-20.dmg","size":52345678,'
    '"sha256":"ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100","min_os":"12.0"},'
    '"ios":{"version":"1.10.0+20","expires":"2027-03-30"}},'
    '"notes":{"zh":["第一条","第二条"],"en":["One"]}}\n';

Future<List<int>> _sign(List<int> bytes) async => ascii.encode(base64Encode(
    (await Ed25519()
            .sign(bytes, keyPair: await Ed25519().newKeyPairFromSeed(_seed)))
        .bytes));

/// 改一处内容后重新签名，确认拒绝的原因是内容而不是签名。
Future<ReleaseInfo> _verifyEdited(void Function(Map<String, dynamic> m) edit,
    {ReleasePlatform platform = ReleasePlatform.android}) async {
  final m = jsonDecode(_manifest) as Map<String, dynamic>;
  edit(m);
  final bytes = utf8.encode(jsonEncode(m));
  return verifyReleaseManifest(
      manifestBytes: bytes,
      signatureBytes: await _sign(bytes),
      platform: platform,
      publicKeys: const [_publicKey]);
}

Matcher _rejects(String reason) => throwsA(isA<ReleaseManifestException>()
    .having((e) => e.reason, 'reason', contains(reason)));

/// 固定的本机版本：不跟着 AppConfig.appVersion 变，升版本时用例不受影响。
const _installed = '1.9.0+15';

void main() {
  Future<ReleaseInfo> verify(
          {List<int>? manifest,
          String signature = '$_signature\n',
          String publicKey = _publicKey,
          ReleasePlatform platform = ReleasePlatform.android}) =>
      verifyReleaseManifest(
          manifestBytes: manifest ?? utf8.encode(_manifest),
          signatureBytes: utf8.encode(signature),
          platform: platform,
          publicKeys: [publicKey]);

  test('固定向量通过，各平台字段正确', () async {
    final android = await verify();
    expect(android.version, '1.10.0+20');
    expect(android.buildNumber, 20);
    expect(android.size, 61234567);
    expect(android.sha256,
        '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff');
    expect('${android.downloadUri}',
        'https://chat.example.com/dl/BatTalk-1.10.0-20.apk');
    expect(android.notesFor('zh'), ['第一条', '第二条']);
    expect(android.notesFor('ja'), ['One']);

    expect((await verify(platform: ReleasePlatform.macos)).file,
        'BatTalk-1.10.0-20.dmg');
    final ios = await verify(platform: ReleasePlatform.ios);
    expect((ios.buildNumber, ios.file, ios.downloadUri), (20, null, null));
  });

  test('清单改一个字节、换公钥、签名损坏都不通过', () async {
    final changed = utf8.encode(_manifest);
    changed[changed.indexOf('6'.codeUnitAt(0))] = '7'.codeUnitAt(0);
    await expectLater(verify(manifest: changed), _rejects('签名'));
    await expectLater(
        verify(publicKey: AppConfig.releaseManifestPublicKey), _rejects('签名'));
    for (final bad in ['', '不是签名', 'AAAA', base64Encode(Uint8List(64))]) {
      await expectLater(verify(signature: bad), _rejects('签名'), reason: bad);
    }
    // 不是 JSON 的内容也停在验签，说明验签之前没有解析
    await expectLater(verify(manifest: utf8.encode('{')), _rejects('签名'));
  });

  test('签名正确但内容不合规则：全部拒绝', () async {
    await expectLater(_verifyEdited((_) {}), completes);
    for (final v in [0, 2, '1', null]) {
      await expectLater(_verifyEdited((m) => m['schema'] = v),
          _rejects('schema'), reason: '$v');
    }
    await expectLater(
        _verifyEdited((m) => (m['platforms'] as Map).remove('android')),
        _rejects('条目'));

    Future<void> rejects(String field, List<Object?> values) async {
      for (final v in values) {
        await expectLater(
            _verifyEdited((m) => m['platforms']['android'][field] = v),
            _rejects(field),
            reason: '$field=$v');
      }
    }

    await rejects('version',
        [null, 20, '1.10.0', '1.10+20', '1.10.0+', '1.10.0+-1', '1.10.0+20\n']);
    await rejects('file', [
      null,
      '../BatTalk-1.10.0-20.apk',
      'x/BatTalk-1.10.0-20.apk',
      'https://evil.example/BatTalk-1.10.0-20.apk',
      '@evil.example/BatTalk-1.10.0-20.apk',
      'BatTalk-1.10.0-20.apk?x',
      'BatTalk-1.10.0-20.apk\n',
      'BatTalk-1.10.0-20.dmg', // 别的平台的包
      'BatTalk-1.10.0-20.exe',
    ]);
    await rejects('sha256', [null, 'ab' * 31, 'ab' * 33, 'zz' * 32]);
    await rejects(
        'size', [null, '61234567', 0, 1024 * 1024 - 1, 300 * 1024 * 1024 + 1]);
  });

  test('超过 64KB 的文件不通过，签名正确也不行', () async {
    final big = utf8.encode(_manifest + ' ' * releaseManifestMaxBytes);
    await expectLater(
        verifyReleaseManifest(
            manifestBytes: big,
            signatureBytes: await _sign(big),
            platform: ReleasePlatform.android,
            publicKeys: const [_publicKey]),
        _rejects('大小'));
  });

  test('只比构建号，不大于本机的不算新版', () async {
    final release = await verify();
    expect(isNewerRelease(release, currentVersion: '1.9.0+19'), isTrue);
    expect(isNewerRelease(release, currentVersion: '9.9.9+19'), isTrue);
    expect(isNewerRelease(release, currentVersion: '1.10.0+20'), isFalse);
    expect(isNewerRelease(release, currentVersion: '1.0.0+21'), isFalse);
    expect(isNewerRelease(release, currentVersion: '1.0.0'), isFalse);
  });

  test('正式来源是 https，明文 http 和相对地址都不允许', () {
    expect(ReleaseSource.baseUrl, AppConfig.releaseBaseUrl);
    expect(ReleaseSource.publicKeys, AppConfig.releaseManifestPublicKeys);
    expect(ReleaseSource.isAllowed(ReleaseSource.manifestUri), isTrue);
    for (final bad in [
      'http://chat.example.com/releases/latest.json',
      'http://127.0.0.1:8000/x',
      'file:///x',
      '/x',
    ]) {
      expect(ReleaseSource.isAllowed(Uri.parse(bad)), isFalse, reason: bad);
    }
  });

  test('多把公钥：任一把通过即可，格式不对的跳过；都不对才拒绝', () async {
    Future<ReleaseInfo> withKeys(List<String> keys) => verifyReleaseManifest(
        manifestBytes: utf8.encode(_manifest),
        signatureBytes: utf8.encode(_signature),
        platform: ReleasePlatform.android,
        publicKeys: keys);
    const other = AppConfig.releaseManifestPublicKey;
    await expectLater(withKeys([other, _publicKey]), completes);
    await expectLater(withKeys([_publicKey, other]), completes);
    await expectLater(withKeys(['坏的', _publicKey]), completes);
    await expectLater(withKeys([other]), _rejects('签名'));
    await expectLater(withKeys([]), _rejects('签名'));
    for (final key in AppConfig.releaseManifestPublicKeys) {
      expect(base64Decode(key), hasLength(32));
    }
  });

  test('min_build：小于它才强制；任一平台写错整份作废', () async {
    final release = await _verifyEdited(
        (m) => m['platforms']['android']['min_build'] = 18);
    expect(release.minBuild, 18);
    expect(isForcedRelease(release, currentVersion: '1.9.0+17'), isTrue);
    expect(isForcedRelease(release, currentVersion: '1.9.0+18'), isFalse);
    final none = await _verifyEdited((_) {});
    expect(isForcedRelease(none, currentVersion: '1.9.0+1'), isFalse);
    final ios = await _verifyEdited(
        (m) => m['platforms']['ios']['min_build'] = 20,
        platform: ReleasePlatform.ios);
    expect(ios.minBuild, 20);

    for (final platform in ['android', 'macos', 'ios']) {
      for (final bad in [21, 0, -1, '18', 18.5, null]) {
        await expectLater(
            _verifyEdited((m) => m['platforms'][platform]['min_build'] = bad),
            _rejects('min_build'),
            reason: '$platform $bad');
      }
    }
  });

  test('AppConfig.appVersion 与 pubspec.yaml 一致', () {
    final version =
        RegExp(r'^version:\s*(\S+)\s*$', multiLine: true)
            .firstMatch(File('pubspec.yaml').readAsStringSync())!
            .group(1);
    expect(AppConfig.appVersion, version);
  });

  group('UpdateService.check', () {
    setUp(() => Hive.openBox(AppConfig.settingsBox, bytes: Uint8List(0)));
    tearDown(Hive.close);

    Future<bool> notBelow() async => false;

    /// 服务器给出改过的清单，签名正确。
    Future<UpdateStatus> check(void Function(Map<String, dynamic> m) edit,
        {bool below = false}) async {
      final m = jsonDecode(_manifest) as Map<String, dynamic>;
      edit(m);
      final bytes = utf8.encode(jsonEncode(m));
      final signature = await _sign(bytes);
      return UpdateService(
        currentVersion: _installed,
        belowMinimum: () async => below,
        publicKeys: const [_publicKey],
        fetchManifestFile: (uri) async => Uint8List.fromList(
            uri.path.endsWith('.sig') ? signature : bytes),
      ).check();
    }

    void setBuild(Map<String, dynamic> m, int build) =>
        m['platforms']['android']['version'] = '1.10.0+$build';

    test('验签不过、取不到、超时都算检查失败', () async {
      // 正式公钥不认测试签名
      final forged = await UpdateService(
        belowMinimum: notBelow,
        fetchManifestFile: (uri) async => Uint8List.fromList(
            utf8.encode(uri.path.endsWith('.sig') ? _signature : _manifest)),
      ).check();
      expect((forged.available, forged.checkFailed), (false, true));

      final offline = await UpdateService(
        belowMinimum: notBelow,
        fetchManifestFile: (_) async => throw const SocketException('test'),
      ).check();
      expect((offline.available, offline.checkFailed), (false, true));

      final slow = await UpdateService(
        belowMinimum: notBelow,
        fetchManifestFile: (_) => Completer<Uint8List>().future,
      ).check(manifestTimeout: const Duration(milliseconds: 20));
      expect((slow.available, slow.checkFailed), (false, true));
    });

    test('强制只认清单的 min_build，服务器说版本过低不算数', () async {
      final optional = await check((_) {}, below: true);
      expect((optional.latest?.buildNumber, optional.force), (20, false));
      final forced =
          await check((m) => m['platforms']['android']['min_build'] = 20);
      expect(forced.force, isTrue);

      // 清单核对过没有新版：服务器说什么都不提示
      await Hive.box(AppConfig.settingsBox).clear();
      final latest = await check((m) => setBuild(m, 1), below: true);
      expect((latest.available, latest.force, latest.checkFailed),
          (false, false, false));
      // 清单取不到：可以提示，但不强制
      final blocked = await UpdateService(
        belowMinimum: () async => true,
        fetchManifestFile: (_) async => throw const SocketException('test'),
      ).check();
      expect((blocked.available, blocked.force, blocked.latest),
          (true, false, null));
    });

    test('重放见过的更旧的清单：算检查失败；同一版和更新的照常', () async {
      expect((await check((m) => setBuild(m, 25))).latest?.buildNumber, 25);
      final replay = await check((m) => setBuild(m, 20));
      expect((replay.latest, replay.checkFailed), (null, true));
      expect((await check((m) => setBuild(m, 25))).latest?.buildNumber, 25);
      expect((await check((m) => setBuild(m, 26))).latest?.buildNumber, 26);
      expect(Hive.box(AppConfig.settingsBox).get(UpdateService.highestSeenKey),
          26);
    });

    test('验签不过的清单不会改动见过的最高构建号', () async {
      await UpdateService(
        belowMinimum: notBelow,
        fetchManifestFile: (uri) async => Uint8List.fromList(
            utf8.encode(uri.path.endsWith('.sig') ? _signature : _manifest)),
      ).check();
      expect(Hive.box(AppConfig.settingsBox).get(UpdateService.highestSeenKey),
          isNull);
    });

    test('最低版本查询有总时长上限，超时或出错不影响清单', () async {
      final watch = Stopwatch()..start();
      for (final below in <Future<bool> Function()>[
        () => Completer<bool>().future,
        () async => throw Exception('test'),
      ]) {
        final status = await UpdateService(
          currentVersion: _installed,
          belowMinimum: below,
          healthTimeout: const Duration(milliseconds: 50),
          publicKeys: const [_publicKey],
          fetchManifestFile: (uri) async => Uint8List.fromList(
              utf8.encode(uri.path.endsWith('.sig') ? _signature : _manifest)),
        ).check();
        expect((status.latest?.buildNumber, status.belowMinimum), (20, false));
      }
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      expect(UpdateService().healthTimeout, const Duration(seconds: 5));
    });

    test('从 /api/health 取本平台的最低版本，形状不对时为空', () {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const body = {
        'data': {
          'upgrade': {'min_android_version': ' 1.9 ', 'min_macos_version': '2.0'}
        }
      };
      expect(UpdateService.minVersionFrom(body), '1.9');
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      expect(UpdateService.minVersionFrom(body), '2.0');
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      for (final bad in [body, null, 'x', const {'data': 1}, const {}]) {
        expect(UpdateService.minVersionFrom(bad), '');
      }
    });

    test('升级地址按平台取内置值', () async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      for (final (platform, url) in [
        (TargetPlatform.android, 'https://chat.example.com/'),
        (TargetPlatform.iOS, AppConfig.testFlightUrl),
        (TargetPlatform.macOS, null),
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        final status = await UpdateService(
          belowMinimum: notBelow,
          fetchManifestFile: (_) async => Uint8List(0),
        ).check();
        expect(status.storeUrl, url);
      }
    });

    test('地址不是 https 时不发请求', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var hits = 0;
      server.listen((r) {
        hits++;
        r.response.close();
      });
      await expectLater(
          UpdateService.fetchSmallFile(
              Uri.parse('http://127.0.0.1:${server.port}/latest.json')),
          throwsA(isA<ReleaseManifestException>()));
      expect(hits, 0);
    });

    test('取文件：不跟随重定向，超过 64KB 就断开', () async {
      ReleaseSource.debugAllowLoopback = true;
      addTearDown(() => ReleaseSource.debugAllowLoopback = false);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final paths = <String>[];
      server.listen((r) async {
        paths.add(r.uri.path);
        if (r.uri.path == '/redirect') {
          await r.response.redirect(Uri.parse('/ok'));
        } else {
          r.response.add(Uint8List(r.uri.path == '/big' ? 65537 : 65536));
          await r.response.close();
        }
      });
      Future<Uint8List> get(String path) => UpdateService.fetchSmallFile(
          Uri.parse('http://127.0.0.1:${server.port}$path'));
      expect(await get('/ok'), hasLength(65536));
      await expectLater(
          get('/big'), throwsA(isA<ReleaseManifestException>()));
      await expectLater(get('/redirect'), throwsA(isA<DioException>()));
      expect(paths, ['/ok', '/big', '/redirect']);
    });
  });
}
