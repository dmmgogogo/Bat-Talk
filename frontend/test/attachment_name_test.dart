// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 附件文件名：对方填的 name / url 不能影响保存位置，上传时不能泄露原文件名
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/user_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/utils/attachment_name.dart';
import 'package:bat_talk/utils/exceptions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:image_picker/image_picker.dart';

import 'image_metadata_fixtures.dart';
import 'photo_test_helpers.dart' show exifJpeg;

const _dir = '/data/user/0/app/cache';

/// 把发往正式域名的请求改道到本机测试服务器，测试不会碰到线上
class _LoopbackOverrides extends HttpOverrides {
  _LoopbackOverrides(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, port);
}

void main() {
  group('sanitizeFileName', () {
    final cases = <String?, String>{
      '报告 2026.pdf': '报告 2026.pdf',
      '../../etc/passwd': 'etcpasswd',
      r'..\..\windows\a.txt': 'windowsa.txt',
      '/etc/hosts': 'etchosts',
      'a/../../b.pdf': 'a....b.pdf',
      '.hidden.txt': 'hidden.txt',
      ' ./.x.txt': 'x.txt',
      'a\u0000b\n\r\t\u007f\u0085.pdf': 'ab.pdf',
      'photo\u202Egpj.exe': 'photogpj.exe',
      'a\u061C\u200E\u200F\u202A\u2066\u2069.pdf': 'a.pdf',
      'a.pdf  ': 'a.pdf',
      '..': 'file',
      '.': 'file',
      '././..': 'file',
      '/': 'file',
      '\u0000': 'file',
      '   ': 'file',
      '': 'file',
      null: 'file',
    };
    cases.forEach((raw, expected) {
      test('${jsonEncode(raw)} -> $expected', () {
        expect(sanitizeFileName(raw), expected);
      });
    });

    test('超长名按 UTF-8 截短，保留后缀，不切坏字符', () {
      for (final char in ['a', '报', '😀']) {
        final result = sanitizeFileName('${char * 300}.pdf');
        expect(utf8.encode(result).length, inInclusiveRange(190, 200));
        expect(result, endsWith('$char.pdf'));
        expect(result.replaceAll(char, ''), '.pdf');
      }
    });

    test('超长后缀不当后缀保留', () {
      final result = sanitizeFileName('a.${'b' * 300}');
      expect(utf8.encode(result).length, 200);
    });
  });

  group('attachmentSavePath', () {
    test('正常文件名原样保存', () {
      expect(attachmentSavePath(_dir, '报告 100%#1.pdf'), '$_dir/报告 100%#1.pdf');
      expect(attachmentSavePath(_dir, 'A.PDF'), '$_dir/A.PDF');
    });

    test('恶意文件名仍落在目标目录内', () {
      for (final raw in [
        '../../databases/keys.json',
        r'..\..\keys.json',
        '/etc/keys.json',
        '..',
        'a/../../../keys.json',
        '%2e%2e%2fkeys.json',
      ]) {
        final path = attachmentSavePath(_dir, raw);
        expect(File(path).parent.path, _dir, reason: raw);
        expect(path.substring(_dir.length + 1), isNot(startsWith('.')));
      }
    });

    test('白名单以外的后缀补 .bin', () {
      expect(attachmentSavePath(_dir, 'x.apk'), '$_dir/x.apk.bin');
      expect(attachmentSavePath(_dir, 'x.pdf.APK'), '$_dir/x.pdf.APK.bin');
      expect(attachmentSavePath(_dir, 'README'), '$_dir/README.bin');
      expect(attachmentSavePath(_dir, null), '$_dir/file.bin');
    });
  });

  test('显示文件名去掉双向控制符，其余原样', () {
    String show(String? raw) => displayFileName(raw, fallback: '未知文件');
    for (final code in [
      0x061C, 0x200E, 0x200F, //
      for (var c = 0x202A; c <= 0x202E; c++) c,
      for (var c = 0x2066; c <= 0x2069; c++) c,
    ]) {
      expect(show('photo${String.fromCharCode(code)}gpj.apk'), 'photogpj.apk',
          reason: code.toRadixString(16));
    }
    expect(show('a/报告 👨‍👩‍👧.pdf'), 'a/报告 👨‍👩‍👧.pdf');
    expect(show('\u202E'), '未知文件');
    expect(show(null), '未知文件');
  });

  test('附件存进专用子目录，不覆盖语音缓存，同名附件互不覆盖', () async {
    final temp = await Directory.systemTemp.createTemp('attachment_path_test');
    addTearDown(() => temp.delete(recursive: true));
    final cache = File('${temp.path}/dec_voice_1a2b.m4a');
    await cache.writeAsString('voice');

    Future<String> save(String url, String name, String content) async {
      final path = await prepareAttachmentPath(temp, url: url, rawName: name);
      await File(path).writeAsString(content);
      return path;
    }

    await save('https://h/1.bin', 'dec_voice_1a2b.m4a', 'evil');
    await save('https://h/1.bin', '../../dec_voice_1a2b.m4a', 'evil');
    expect(await cache.readAsString(), 'voice');

    final a = await save('https://h/a.bin', '报告.pdf', 'a');
    final b = await save('https://h/b.bin', '报告.pdf', 'b');
    expect(await File(a).readAsString(), 'a');
    expect(a, startsWith('${temp.path}/attachments/'));
    expect(a, endsWith('/报告.pdf'));
    expect(b, isNot(a));
    expect(await save('https://h/a.bin', '报告.pdf', 'a2'), a);
  });

  test('发送前检查类型和大小，上限按密文计算', () {
    const mb = 1024 * 1024;
    const type = 'attachment_type_unsupported';
    const image = 'attachment_image_too_large';
    const file = 'attachment_file_too_large';
    // main 分支后端 UploadFile 的 allowedExts
    const allowed = 'jpg jpeg png gif webp pdf doc docx xls xlsx ppt pptx txt '
        'zip rar 7z mp3 mp4 mov avi csv json xml html '
        'm4a aac webm ogg wav opus';
    for (final ext in allowed.split(' ')) {
      expect(attachmentRejectReason('a.$ext', 1), isNull, reason: ext);
    }
    for (final name in ['a.apk', 'a.pdf.exe', 'README', '', 'a.bin']) {
      expect(attachmentRejectReason(name, 1), type, reason: name);
    }
    expect(attachmentRejectReason('a.JPG', 10 * mb - 16), isNull);
    expect(attachmentRejectReason('a.JPG', 10 * mb - 15), image);
    expect(attachmentRejectReason('a.pdf', 50 * mb - 16), isNull);
    expect(attachmentRejectReason('a.pdf', 50 * mb - 15), file);
  });

  test('检查失败的文案三种语言都有', () {
    for (final key in [
      'attachment_type_unsupported',
      'attachment_image_too_large',
      'attachment_file_too_large',
    ]) {
      final texts = {for (final l in AppLanguage.values) AppText(l).t(key)};
      expect(texts, hasLength(3), reason: key);
      expect(texts, isNot(contains(key)));
    }
  });

  test('resolveInDirectory 拒绝目录外和目录本身', () {
    for (final name in ['../x', '..', '.', '', 'a/../..', '../cache2/x']) {
      expect(() => resolveInDirectory(_dir, name), throwsArgumentError,
          reason: name);
    }
    expect(resolveInDirectory(_dir, 'a.pdf'), '$_dir/a.pdf');
  });

  test('语音后缀：先看 name，再看旧 URL，都不行用 .m4a', () {
    const bin = 'https://h/uploads/messages/1_2_ab.bin';
    expect(voiceFileExtension(name: 'voice_1.m4a', url: bin), '.m4a');
    expect(voiceFileExtension(name: 'voice_1.WAV', url: bin), '.wav');
    expect(voiceFileExtension(url: 'https://h/a.wav?x=1.mp3'), '.wav');
    expect(voiceFileExtension(name: 'voice', url: 'https://h/a.aac'), '.aac');
    expect(voiceFileExtension(url: bin), '.m4a');
    expect(voiceFileExtension(name: 'x.apk', url: bin), '.m4a');
    expect(voiceFileExtension(name: 'a.m4a/../../b', url: bin), '.m4a');
    expect(voiceFileExtension(name: 'a', url: 'https://h/a.b/c'), '.m4a');
  });

  test('randomUploadFileName 格式固定且每次不同', () {
    final names = List.generate(200, (_) => randomUploadFileName()).toSet();
    expect(names, hasLength(200));
    for (final name in names) {
      expect(name, matches(RegExp(r'^[0-9a-f]{32}\.bin$')));
    }
  });

  group('实际发出的上传请求', () {
    late Directory temp;
    late HttpServer server;
    late String body;
    var requests = 0;

    // Dio 会缓存第一次创建的 HttpClient，整组共用一台服务器
    setUpAll(() async {
      temp = await Directory.systemTemp.createTemp('attachment_name_test');
      Hive.init(temp.path);
      await Hive.openBox(AppConfig.userBox);
      await Hive.openBox(AppConfig.settingsBox);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      HttpOverrides.global = _LoopbackOverrides(server.port);
      server.listen((request) async {
        final bytes = await request.expand((chunk) => chunk).toList();
        body = latin1.decode(bytes);
        requests++;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({
          'code': 200,
          'data': {
            'url': '/uploads/messages/1.bin',
            'name': 'server.bin',
            'avatar': '/uploads/a.jpg',
            'avatar_url': '/uploads/a.jpg',
          },
        }));
        await request.response.close();
      });
    });

    tearDownAll(() async {
      HttpOverrides.global = null;
      await server.close(force: true);
      await Hive.close();
      await temp.delete(recursive: true);
    });

    void expectHidden(
        Map<String, dynamic> result, String realName, String ext) {
      final names =
          RegExp('filename="([^"]*)"').allMatches(body).map((m) => m[1]);
      expect(names, [matches(RegExp('^[0-9a-f]{32}\\$ext\$'))]);
      expect(body, isNot(contains('secret-plan')));
      expect(result['name'], realName);
      expect(result['url'], '/uploads/messages/1.bin');
    }

    test('uploadEncryptedFile 不带原文件名，返回值保留原文件名', () async {
      final file = File('${temp.path}/secret-plan.pdf');
      await file.writeAsBytes(utf8.encode('secret-plan body'));
      final result =
          await MessageService().uploadEncryptedFile(XFile(file.path));
      expectHidden(result, 'secret-plan.pdf', '.bin');
      expect(result['size'], 16);
    });

    test('uploadEncryptedBytes 不带原文件名，返回值保留原文件名', () async {
      final result = await MessageService().uploadEncryptedBytes(
          bytes: utf8.encode('secret-plan'), filename: 'secret-plan.wav');
      expectHidden(result, 'secret-plan.wav', '.wav');
    });

    test('语音用 .m4a，作为文件发送的 m4a 仍用 .bin', () async {
      final file = File('${temp.path}/secret-plan.m4a');
      await file.writeAsString('x');
      final service = MessageService();
      expectHidden(
          await service.uploadEncryptedFile(XFile(file.path), isVoice: true),
          'secret-plan.m4a',
          '.m4a');
      expectHidden(await service.uploadEncryptedFile(XFile(file.path)),
          'secret-plan.m4a', '.bin');
    });

    test('头像、群头像：不带定位、机型和原文件名，方向还在；处理不了的不上传', () async {
      const turned = '\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06';
      for (final upload in <Future<String> Function(XFile)>[
        UserService().uploadAvatar,
        (file) => GroupService().uploadGroupAvatar(7, file),
      ]) {
        for (final (name, bytes, sent) in [
          ('a.jpg', exifJpeg, 'avatar.jpg'),
          ('b.png', gpsPng, 'avatar.png'),
          ('c.webp', gpsWebp, 'avatar.webp'),
          ('d.heic', gpsHeic, 'avatar.png'),
        ]) {
          final file = File('${temp.path}/secret-$name')
            ..writeAsBytesSync(bytes);
          expect(await upload(XFile(file.path)), '/uploads/a.jpg');
          expect(body, contains('filename="$sent"'));
          expect(body.toLowerCase(), isNot(contains('secret')), reason: name);
          expect(body, isNot(contains('2026:01:02')), reason: name);
          if (name != 'd.heic') expect(body, contains(turned), reason: name);
        }
        final before = requests;
        final broken = File('${temp.path}/x.jpg')..writeAsStringSync('不是图片');
        await expectLater(
            upload(XFile(broken.path)), throwsA(isA<AppException>()));
        expect(requests, before);
      }
    });

    test('不允许的附件在上传前报当前语言的提示', () async {
      await Hive.box(AppConfig.settingsBox).put('app_language', 'zh');
      final before = requests;
      final apk = File('${temp.path}/a.apk');
      await apk.writeAsString('x');
      final big = File('${temp.path}/big.jpg');
      final handle = await big.open(mode: FileMode.write);
      await handle.truncate(10 * 1024 * 1024);
      await handle.close();

      Matcher failsWith(String message) => throwsA(
          isA<AppException>().having((e) => e.toString(), 'toString', message));
      final service = MessageService();
      await expectLater(
          service.uploadEncryptedFile(XFile(apk.path)), failsWith('不支持的文件格式'));
      await expectLater(service.uploadEncryptedFile(XFile(big.path)),
          failsWith('图片不能超过 10MB'));
      await expectLater(
          service.uploadEncryptedBytes(bytes: [1], filename: 'a.exe'),
          failsWith('不支持的文件格式'));
      expect(requests, before);
    });
  });
}
