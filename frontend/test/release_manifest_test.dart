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
      publicKeyBase64: _publicKey);
}

Matcher _rejects(String reason) => throwsA(isA<ReleaseManifestException>()
    .having((e) => e.reason, 'reason', contains(reason)));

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
          publicKeyBase64: publicKey);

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
            publicKeyBase64: _publicKey),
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
    expect(ReleaseSource.publicKeyBase64, AppConfig.releaseManifestPublicKey);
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

  group('UpdateService.check', () {
    const none =
        UpgradeCheckResult(updateAvailable: false, forceUpgrade: false);

    test('验签不过按没有新版处理，不算没查到；清单取不到要标出来', () async {
      // 正式公钥不认测试签名
      final forged = await UpdateService(
        minimumCheck: () async => none,
        fetchManifestFile: (uri) async => Uint8List.fromList(
            utf8.encode(uri.path.endsWith('.sig') ? _signature : _manifest)),
      ).check();
      expect((forged.available, forged.manifestFailed), (false, false));

      final offline = await UpdateService(
        minimumCheck: () async => none,
        fetchManifestFile: (_) async => throw const SocketException('test'),
      ).check();
      expect((offline.available, offline.manifestFailed), (false, true));

      final slow = await UpdateService(
        minimumCheck: () async => const UpgradeCheckResult(
            updateAvailable: true,
            forceUpgrade: true,
            message: 'm',
            minRequiredVersion: '1.10.0'),
        fetchManifestFile: (_) => Completer<Uint8List>().future,
      ).check(manifestTimeout: const Duration(milliseconds: 20));
      expect((slow.force, slow.belowMinimum, slow.manifestFailed),
          (true, true, true));
      expect((slow.minVersion, slow.message), ('1.10.0', 'm'));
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
          minimumCheck: () async => none,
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
