// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/services/update/android_apk_installer.dart';
import 'package:bat_talk/services/update/release_manifest.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';

/// 下载地址写死为 https 的下载站。把连接接到本机服务，请求内容不变。
class _ToLocalServer extends HttpOverrides {
  _ToLocalServer(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, port);
}

void main() {
  final apk = Uint8List.fromList(List.generate(300000, (i) => i * 7 % 256));
  late Directory temp;
  late HttpServer server;
  late Future<void> Function(HttpRequest request) respond;
  final requests = <String>[];
  final opened = <String>[];
  var checkedPackages = 0;
  var sameApp = true;
  var opens = true;

  ReleaseInfo release({int? size, String? hash}) => ReleaseInfo(
        platform: ReleasePlatform.android,
        version: '1.10.0+20',
        buildNumber: 20,
        file: 'BatTalk-1.10.0-20.apk',
        size: size ?? apk.length,
        sha256: hash ?? '${sha256.convert(apk)}',
      );

  Directory updateDir() => Directory('${temp.path}/update');

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('apk_installer');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    respond = (r) async => r.response.add(apk);
    requests.clear();
    opened.clear();
    checkedPackages = 0;
    sameApp = true;
    opens = true;
    server.listen((r) async {
      requests.add('${r.headers.value('host')}${r.uri.path}');
      try {
        await respond(r);
        await r.response.close();
      } catch (_) {} // 客户端中途断开
    });
    HttpOverrides.global = _ToLocalServer(server.port);
    AndroidApkInstaller.cacheDirectory = () async => temp;
    AndroidApkInstaller.matchesInstalledApp = (path) async {
      checkedPackages++;
      return sameApp;
    };
    AndroidApkInstaller.openInstaller = (path) async {
      // 打开安装器时文件必须完整
      expect(await File(path).readAsBytes(), apk);
      opened.add(path);
      return opens;
    };
  });

  tearDown(() async {
    HttpOverrides.global = null;
    await server.close(force: true);
    await temp.delete(recursive: true);
  });

  const installer = AndroidApkInstaller();

  test('下载、校验、打开安装器；先清掉旧文件，进度到 1', () async {
    await updateDir().create();
    await File('${updateDir().path}/old.apk').writeAsString('x');
    final progress = <double>[];
    expect(
        await installer.downloadAndInstall(release(), onProgress: progress.add),
        ApkInstallResult.installerOpened);
    expect(requests, ['chat.example.com/dl/BatTalk-1.10.0-20.apk']);
    expect(opened, ['${updateDir().path}/BatTalk-1.10.0-20.apk']);
    expect(updateDir().listSync().map((e) => e.path), opened);
    expect(progress.last, 1);
  });

  test('哈希不符、大小不符：不核对包名、不打开安装器，目录删掉', () async {
    for (final bad in [
      release(hash: 'ab' * 32),
      release(size: apk.length + 1),
      release(size: apk.length - 1),
    ]) {
      expect(await installer.downloadAndInstall(bad),
          ApkInstallResult.verifyFailed);
      expect(checkedPackages, 0);
      expect(opened, isEmpty);
      expect(updateDir().existsSync(), isFalse);
    }
  });

  test('超出清单大小时马上断开，不会把磁盘写满', () async {
    var stop = false;
    addTearDown(() => stop = true);
    respond = (r) async {
      r.response.bufferOutput = false;
      while (!stop) {
        r.response.add(apk);
        await r.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    };
    expect(await installer.downloadAndInstall(release()),
        ApkInstallResult.verifyFailed);
    expect(updateDir().existsSync(), isFalse);
  });

  test('包名或签名证书不同：不打开安装器，目录删掉', () async {
    sameApp = false;
    expect(await installer.downloadAndInstall(release()),
        ApkInstallResult.verifyFailed);
    expect(checkedPackages, 1);
    expect(opened, isEmpty);
    expect(updateDir().existsSync(), isFalse);
  });

  test('原生核对抛异常时同样不安装', () async {
    AndroidApkInstaller.matchesInstalledApp =
        (_) async => throw Exception('test');
    expect(await installer.downloadAndInstall(release()),
        ApkInstallResult.downloadFailed);
    expect(opened, isEmpty);
    expect(updateDir().existsSync(), isFalse);
  });

  test('不跟随重定向，404 和中途断开都算下载失败，目录删掉', () async {
    for (final reply in <Future<void> Function(HttpRequest)>[
      (r) => r.response.redirect(Uri.parse('https://evil.example/x.apk')),
      (r) async => r.response.statusCode = 404,
      (r) async {
        r.response.contentLength = apk.length;
        final socket = await r.response.detachSocket();
        socket.add(apk.sublist(0, 1000));
        await socket.flush();
        socket.destroy();
      },
    ]) {
      requests.clear();
      respond = reply;
      expect(await installer.downloadAndInstall(release()),
          ApkInstallResult.downloadFailed);
      expect(requests, hasLength(1));
      expect(opened, isEmpty);
      expect(updateDir().existsSync(), isFalse);
    }
  });

  test('下载途中取消：目录干净，之后可以重新下载', () async {
    final hang = Completer<void>();
    respond = (r) async {
      r.response.bufferOutput = false;
      r.response.contentLength = apk.length;
      r.response.add(apk.sublist(0, 100000));
      await r.response.flush();
      await hang.future;
    };
    final cancel = CancelToken();
    final result = installer.downloadAndInstall(release(),
        cancelToken: cancel, onProgress: (_) => cancel.cancel());
    // 取消后马上再点，要等上一次清理完，不能互相删文件
    final again = installer.downloadAndInstall(release());
    expect(await result, ApkInstallResult.cancelled);
    respond = (r) async => r.response.add(apk);
    hang.complete();
    expect(await again, isNot(ApkInstallResult.cancelled));
    expect(await installer.downloadAndInstall(release()),
        ApkInstallResult.installerOpened);
  });

  test('下载完、核对时取消：不打开安装器，目录干净', () async {
    final cancel = CancelToken();
    AndroidApkInstaller.matchesInstalledApp = (_) async {
      cancel.cancel();
      return true;
    };
    expect(await installer.downloadAndInstall(release(), cancelToken: cancel),
        ApkInstallResult.cancelled);
    expect(opened, isEmpty);
    expect(updateDir().existsSync(), isFalse);
  });

  test('已下好的包核对哈希后直接用；坏的重新下载', () async {
    await installer.downloadAndInstall(release());
    expect(await installer.downloadAndInstall(release()),
        ApkInstallResult.installerOpened);
    expect(requests, hasLength(1));

    final bad = Uint8List.fromList(apk)..[100] ^= 1;
    await File(opened.first).writeAsBytes(bad);
    expect(await installer.downloadAndInstall(release()),
        ApkInstallResult.installerOpened);
    expect(requests, hasLength(2));

    // 复用的包一样要核对包名和签名
    sameApp = false;
    expect(await installer.downloadAndInstall(release()),
        ApkInstallResult.verifyFailed);
    expect(updateDir().existsSync(), isFalse);
  });

  test('启动清理：只留正要装的那一版', () async {
    await AndroidApkInstaller.cleanUp(); // 目录不存在也不报错
    await updateDir().create();
    for (final name in ['a.apk', 'b.apk']) {
      await File('${updateDir().path}/$name').writeAsString(name);
    }
    await AndroidApkInstaller.cleanUp(keep: 'b.apk');
    expect(updateDir().listSync().map((e) => e.path),
        ['${updateDir().path}/b.apk']);
    await AndroidApkInstaller.cleanUp();
    expect(updateDir().listSync(), isEmpty);
  });

  test('打不开安装器：保留文件，报 openFailed', () async {
    opens = false;
    expect(await installer.downloadAndInstall(release()),
        ApkInstallResult.openFailed);
    expect(File(opened.single).existsSync(), isTrue);
  });
}
