// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 附件 payload 由发送者填写（规格 1.4）：地址、跳转、字段类型、文件名、打开方式。
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/attachment_service.dart';
import 'package:bat_talk/services/audio_service.dart';
import 'package:bat_talk/utils/attachment_name.dart';
import 'package:bat_talk/utils/attachment_payload.dart';
import 'package:bat_talk/utils/truncate_preview.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const prod = 'https://bat-talk.example.com', dev = 'http://localhost:8080';

  test('只允许本服务主机的附件目录', () {
    for (final ok in [
      '/uploads/messages/a.jpg',
      'uploads/messages/a.jpg',
      '$prod/uploads/messages/a.jpg',
      'http://localhost:8080/uploads/messages/a.jpg',
      'http://192.168.1.5:8080/uploads/messages/a.jpg',
    ]) {
      expect('${trustedAttachmentUri(ok)}', '$prod/uploads/messages/a.jpg',
          reason: ok);
    }
    for (final bad in [
      '',
      'https://evil.example/uploads/messages/a.jpg',
      'https://bat-talk.example.com.evil.example/uploads/messages/a.jpg',
      'https://bat-talk.example.com@evil.example/uploads/messages/a.jpg',
      'https://evil@bat-talk.example.com/uploads/messages/a.jpg',
      '//evil.example/uploads/messages/a.jpg',
      'file:///uploads/messages/a.jpg',
      '$prod/uploads/avatars/a.jpg',
      '$prod/uploads/messages/../../api/v1/x',
      '$prod/uploads/messages/%2e%2e/%2e%2e/api',
      '$prod/uploads/messages/..%2f..%2fapi',
      '$prod/uploads/messages/%252e%252e%252fapi',
      '$prod/uploads/messages/..%5capi',
      '$prod/uploads/messages/%ff',
      'http://[bad/uploads/messages/a',
      // 以下几条会进 resolveFileUrl 的旧地址改写
      'http://[192.168./uploads/messages/a.jpg',
      'http://localhost:8080:x/uploads/messages/a.jpg',
      // 只收恰好一段文件名
      '/uploads/messages/',
      '/uploads/messages/.',
      '/uploads/messages/..',
      '/uploads/messages/%2e',
      '/uploads/messages/%2e%2e',
      '/uploads/messages/%2E%2E',
      '/uploads/messages/a/b.jpg',
      '/uploads/messages//a.jpg',
      '/uploads/messages/a%20b.jpg',
      '/uploads/messages/a b.jpg',
      '/uploads/messages/图.jpg',
      '/uploads/messages/a;b',
    ]) {
      expect(trustedAttachmentUri(bad), isNull, reason: bad);
    }
  });

  test('后端生成的文件名都收', () {
    for (final name in ['12_1766400000_0a1b2c3d4e5f6071.bin', 'a-b_c.d.m4a']) {
      expect(trustedAttachmentUri('/uploads/messages/$name')?.path,
          '/uploads/messages/$name');
    }
  });

  test('畸形地址：两层都不抛异常', () {
    const bad = 'http://[192.168./uploads/messages/a.jpg';
    expect(AppConfig.resolveFileUrl(bad), bad);
    expect(attachmentUriOn(prod, bad), isNull);
  });

  test('缓存名随地址、密钥、iv 变化，语音是 sha256', () {
    String voice(String url, String? key, String? iv) =>
        AudioService.voiceCacheFileName(url, fileKey: key, fileIv: iv);
    final names = {
      voice('u', 'k', 'i'),
      voice('v', 'k', 'i'),
      voice('u', 'l', 'i'),
      voice('u', 'k', 'j'),
      voice('u', null, null),
    };
    expect(names, hasLength(5));
    expect(voice('u', 'k', 'i'),
        'dec_voice_${sha256.convert('u|k|i'.codeUnits)}.m4a');
  });

  test('开发环境：http 加端口，相对和完整地址都行', () {
    const good = '$dev/uploads/messages/a.jpg';
    expect('${attachmentUriOn(dev, good)}', good);
    expect(attachmentUriOn(dev, '$prod/uploads/messages/a.jpg'), isNull);
  });

  test('协议和端口取自本服务，不取自对方', () {
    expect('${trustedAttachmentUri('http://192.168.1.1:99999999/uploads/messages/a')}',
        '$prod/uploads/messages/a');
    expect(
        '${attachmentUriOn(prod, 'http://bat-talk.example.com:81/uploads/messages/a')}',
        '$prod/uploads/messages/a');
  });

  test('不可信的地址不发请求', () async {
    var calls = 0;
    AttachmentService.fetch = (_) async {
      calls++;
      return Uint8List(0);
    };
    addTearDown(
        () => AttachmentService.fetch = AttachmentService.fetchWithoutRedirect);
    await expectLater(
        const AttachmentService().download('https://evil.example/a'),
        throwsA(isA<UntrustedAttachmentException>()));
    expect(calls, 0);
    await const AttachmentService().download('/uploads/messages/a');
    expect(calls, 1);
  });

  test('不跟随重定向', () async {
    var leaked = 0;
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    other.listen((r) {
      leaked++;
      r.response.close();
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) {
      if (r.uri.path == '/ok') {
        r.response.write('ok');
      } else {
        r.response.statusCode = 302;
        r.response.headers.set('location', 'http://localhost:${other.port}/');
      }
      r.response.close();
    });
    addTearDown(() => other.close(force: true));
    addTearDown(() => server.close(force: true));
    final base = Uri.parse('http://127.0.0.1:${server.port}');
    expect(await AttachmentService.fetchWithoutRedirect(base.resolve('/ok')),
        'ok'.codeUnits);
    await expectLater(
        AttachmentService.fetchWithoutRedirect(base.resolve('/jump')),
        throwsException);
    expect(leaked, 0);
  });

  test('字段类型不对按缺省处理', () {
    final p = AttachmentPayload.parse(
        '{"url":"/u","name":3,"size":"9","duration":[],"file_key":1,"file_iv":{}}')!;
    expect((p.name, p.size, p.duration, p.isEncrypted), (null, 0, 0, false));
    expect(AttachmentPayload.parse('{"url":"/u","size":-1,"duration":2.7}'),
        isA<AttachmentPayload>()
            .having((p) => p.size, 'size', 0)
            .having((p) => p.duration, 'duration', 2));
    expect(nonNegativeInt(double.infinity), 0);
    expect(nonNegativeInt(double.nan), 0);
    expect(nonNegativeInt(1e300, max: 9), 9);
    for (final bad in [null, '', 'x', '[]', '1', '{}', '{"url":1}']) {
      expect(AttachmentPayload.parse(bad), isNull, reason: '$bad');
    }
    expect(
        AttachmentPayload.parse('{"url":"/u","file_key":"a","file_iv":"b"}')!
            .isEncrypted,
        isTrue);
  });

  test('文件名：压空白、中间省略、始终露出真实后缀', () {
    String show(String s) => displayFileName(s, fallback: '-');
    expect(show('a.pdf${' ' * 80}.exe'), 'a.pdf .exe');
    expect(show('a.pdf${'\u3000\u00a0\n' * 80}.exe'), 'a.pdf .exe');
    final long = show('发票.pdf${'_' * 200}.exe');
    expect(long, startsWith('发票.pdf'));
    expect(long, contains('…'));
    expect(long, endsWith('.exe'));
    expect(long.length, 28);
    expect(show('😀' * 50).runes, isNot(contains(0xFFFD)));
    expect(show('a\ud800.exe'), 'a.exe');
    expect(truncatePreview('${'a' * 29}😀b', 30), '${'a' * 29}😀...');
  });

  test('html、xml 只走分享，其他先打开，打不开再分享', () async {
    final log = <String>[];
    var canOpen = true;
    final open = AttachmentService.openFile, share = AttachmentService.shareFile;
    addTearDown(() {
      AttachmentService.openFile = open;
      AttachmentService.shareFile = share;
    });
    AttachmentService.openFile = (p) async {
      log.add('open $p');
      return canOpen;
    };
    AttachmentService.shareFile = (p) async => log.add('share $p');
    Future<List<String>> present(String path) async {
      log.clear();
      await const AttachmentService().present(path);
      return [...log];
    }

    expect(await present('/d/a.HTML'), ['share /d/a.HTML']);
    expect(await present('/d/a.xml'), ['share /d/a.xml']);
    expect(await present('/d/a.pdf'), ['open /d/a.pdf']);
    canOpen = false;
    expect(await present('/d/a.pdf'), ['open /d/a.pdf', 'share /d/a.pdf']);
  });
}
