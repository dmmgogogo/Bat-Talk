// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 聊天列表拍照：去掉拍摄信息、权限、预览重拍、选人限制、后台发送、部分失败重试、临时文件清理。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart' show navigatorKey;
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/providers/photo_outbox_provider.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/e2ee/message_codec_v3.dart';
import 'package:bat_talk/services/chat_local_state.dart';
import 'package:bat_talk/services/file_crypto_service.dart';
import 'package:bat_talk/services/local_content_cleaner.dart';
import 'package:bat_talk/services/local_store.dart';
import 'package:bat_talk/services/message_id_ledger.dart';
import 'package:bat_talk/services/outgoing_image.dart';
import 'package:bat_talk/services/photo_capture.dart';
import 'package:bat_talk/services/photo_outbox_store.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/unsent_messages.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/route_stack.dart';
import 'package:bat_talk/ui/screens/call/start_call.dart';
import 'package:bat_talk/ui/screens/camera/photo_flow.dart';
import 'package:bat_talk/ui/screens/camera/photo_preview_screen.dart';
import 'package:bat_talk/ui/screens/camera/photo_recipients_screen.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/groups/group_chat_screen.dart';
import 'package:bat_talk/ui/screens/home/conversations_tab.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/tg_metrics.dart';
import 'package:bat_talk/ui/widgets/photo_sending.dart';
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:bat_talk/utils/exceptions.dart';
import 'package:bat_talk/utils/photo_metadata.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
// ignore: depend_on_referenced_packages
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'contact_key_test_helpers.dart';
import 'image_metadata_fixtures.dart';
import 'photo_test_helpers.dart';

class _Recorder extends ConversationsNotifier {
  _Recorder(super.service);
  int sent = 0;
  @override
  void onMessageSent(Message message, {required int contactUserId}) => sent++;
}

class _Channel implements WebSocketChannel {
  final _incoming = StreamController<dynamic>();
  @override
  Stream<dynamic> get stream => _incoming.stream;
  @override
  Future<void> get ready async {}
  @override
  WebSocketSink get sink => _Sink();
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Sink implements WebSocketSink {
  @override
  void add(dynamic data) {}
  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  const t = AppText(AppLanguage.zh);
  final signal = SignalProtocolService();
  final groupKey = Uint8List.fromList(List.generate(32, (i) => i + 1));
  final people = <int, Person>{};
  late Box keys;
  late Directory temp;
  late FakeMessages messages;
  late FakeCamera camera;
  late FakeKeySource source;
  late Person me;
  var uid = 52000;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('photo_hive')).path);
    await initializeDateFormatting('zh_CN');
    DesktopLayout.debugOverride = true;
    await LocalStore.init();
    DesktopLayout.debugOverride = null;
    keys = await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    await openMemoryBox(AppConfig.settingsBox);
    String seg(Object m) => base64Url.encode(utf8.encode(jsonEncode(m)));
    await (await openMemoryBox(AppConfig.userBox)).put(
        'token', '${seg({'a': 1})}.${seg({'exp': 9999999999})}.signature');
    await openMemoryBox('chat_local_state');
    await openMemoryBox('sync_state');
    for (final id in [bob, carol, dave, erin, stranger]) {
      people[id] = await Person.create();
    }
  });
  tearDownAll(LocalStore.debugReset);

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    mockPlugins();
    temp = Directory.systemTemp.createTempSync('photo_tmp');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => temp.path);
    await keys.clear();
    await Hive.box(AppConfig.settingsBox).clear();
    await Hive.box('chat_local_state').clear();
    await Hive.box(AppConfig.settingsBox).put('app_language', 'zh');
    uid++;
    await openMemoryBox(MessageIdLedger.boxName(prefixOf(uid)));
    for (final id in [bob, carol, erin]) {
      await openMemoryBox('chat_msg_${prefixOf(uid)}$id');
    }
    await openMemoryBox('group_msg_${prefixOf(uid)}$hikers');
    me = await Person.create();
    source = FakeKeySource();
    for (final MapEntry(key: id, value: person) in people.entries) {
      source.current[id] = person.key.base64;
    }
    signal.contactKeys
      ..resetForTest()
      ..source = source;
    await keys.put('${prefixOf(uid)}local_keypair', await me.storedJson());
    await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
    await Hive.box(AppConfig.userBox).put('user_id', uid);
    for (final id in [bob, carol, erin]) {
      await signal.contactKeys.refresh(id);
    }
    await signal.saveGroupKey(hikers, groupKey, 1);
    FakeFriends.reset();
    messages = FakeMessages()
      ..conversations = [
        chatWith(bob, '小林', '周末去爬山吗？', 30),
        chatWith(stranger, '路人', '你好', 10),
      ];
    camera = FakeCamera()..dir = temp;
    ImagePickerPlatform.instance = camera;
    PhotoCapture.debugReset();
    PhotoOutboxStore.debugReset();
    photoCallActive = () => false;
  });
  tearDown(() {
    DesktopLayout.debugOverride = null;
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  /// 临时目录里剩下的文件。
  List<String> files() => [
        for (final e in temp.listSync(recursive: true))
          if (e is File) e.path
      ];

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(done(), isTrue, reason: '等不到结果');
  }

  group('去掉拍摄信息', () {
    test('定位、机型、注释都没有了，方向还在', () async {
      final raw = latin1.decode(exifJpeg);
      expect(raw, contains('SecretMaker'), reason: '样本里本来有');
      expect(raw, contains('2026:01:02'));
      expect(raw, contains('SecretComment'));
      final clean = stripPhotoMetadata(exifJpeg);
      final text = latin1.decode(clean);
      for (final secret in ['Secret', '2026:01:02']) {
        expect(text, isNot(contains(secret)));
      }
      Future<(int, int)> sizeOf(Uint8List bytes) async {
        final frame = await (await ui.instantiateImageCodec(bytes)).getNextFrame();
        return (frame.image.width, frame.image.height);
      }

      expect(await sizeOf(clean), (8, 16), reason: '16×8 按方向 6 转成竖的');
      expect(await sizeOf(clean), await sizeOf(exifJpeg));
      expect(stripPhotoMetadata(clean), clean, reason: '再处理一遍不变');
    });

    test('结束标记后面附带的内容不要', () {
      final clean = stripPhotoMetadata(Uint8List.fromList(
          [...exifJpeg, ...utf8.encode('SecretTrailer')]));
      expect(latin1.decode(clean), isNot(contains('SecretTrailer')));
      expect(clean.sublist(clean.length - 2), [0xFF, 0xD9]);
    });

    test('不是完整的 JPEG 就报错，不会原样发出去', () {
      for (final bad in [
        Uint8List(0),
        Uint8List.fromList(utf8.encode('not a photo')),
        Uint8List.sublistView(exifJpeg, 0, exifJpeg.length - 2),
        Uint8List.sublistView(exifJpeg, 0, 30),
      ]) {
        expect(() => stripPhotoMetadata(bad), throwsFormatException);
      }
    });
  });

  group('各种格式', () {
    Future<({int w, int h, int frames})> look(Uint8List bytes) async {
      final codec = await ui.instantiateImageCodec(bytes);
      final image = (await codec.getNextFrame()).image;
      return (w: image.width, h: image.height, frames: codec.frameCount);
    }

    void expectNoSecret(Uint8List bytes, {String? reason}) {
      final raw = latin1.decode(bytes);
      expect(raw, isNot(contains('Secret')), reason: reason);
      expect(raw, isNot(contains('2026:01:02')), reason: reason);
    }

    for (final (name, source, extension) in [
      ('JPEG', exifJpeg, '.jpg'),
      ('PNG', gpsPng, '.png'),
      ('WebP', gpsWebp, '.webp'),
      ('动图 WebP', gpsAnimatedWebp, '.webp'),
      ('动图 GIF', taggedGif, '.gif'),
    ]) {
      test('$name：信息去掉，尺寸、方向、帧数不变', () async {
        expect(latin1.decode(source), contains('Secret'));
        final clean = stripImageMetadata(source)!;
        expect(clean.extension, extension);
        expectNoSecret(clean.bytes);
        // 动图 WebP 的样本把 EXIF 写成带前缀的，解码器认不出方向；重新写过之后认得出
        expect(
            await look(clean.bytes),
            name == '动图 WebP'
                ? (w: 8, h: 16, frames: 3)
                : await look(source));
        expect((await look(clean.bytes)).frames, name.startsWith('动图') ? 3 : 1);
        expect(stripImageMetadata(clean.bytes)!.bytes, clean.bytes,
            reason: '再处理一遍不变');
        for (final cut in [source.length ~/ 2, source.length - 3]) {
          expect(
              () => stripImageMetadata(Uint8List.sublistView(source, 0, cut)),
              throwsFormatException);
        }
      });
    }

    test('PNG 和 WebP 的方向标记留着', () {
      const turned = '\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06';
      for (final source in [gpsPng, gpsWebp, gpsAnimatedWebp]) {
        expect(latin1.decode(stripImageMetadata(source)!.bytes),
            contains(turned));
      }
    });

    test('HEIC 转成 PNG：竖着的还是竖着', () async {
      expect(latin1.decode(gpsHeic), contains('SecretMaker'));
      expect(stripImageMetadata(gpsHeic), isNull);
      final clean = await cleanImage(gpsHeic);
      expect(clean.extension, '.png');
      expectNoSecret(clean.bytes);
      expect(await look(clean.bytes), (w: 32, h: 64, frames: 1));
      expect(await look((await cleanImage(gpsHeic, maxSide: 16)).bytes),
          (w: 8, h: 16, frames: 1));
    });

    test('读不懂的不发，也不留副本', () async {
      final file = File('${temp.path}/a.jpg')..writeAsStringSync('不是图片');
      var sent = 0;
      await expectLater(
          withCleanImage(XFile(file.path), (_) async => sent++),
          throwsA(isA<AppException>().having(
              (e) => e.message, 'message', t.t('image_unreadable'))));
      expect(sent, 0);
      expect(files(), [file.path]);
    });

    test('安卓选动图：换回没缩放过的原图；静态图用缩放过的', () async {
      const uuid = '01234567-89ab-cdef-0123-456789abcdef';
      Directory('${temp.path}/$uuid').createSync();
      for (final (name, original, animated) in [
        ('a.gif', taggedGif, true),
        ('b.webp', gpsAnimatedWebp, true),
        ('c.webp', gpsWebp, false),
      ]) {
        File('${temp.path}/$uuid/$name').writeAsBytesSync(original);
        final scaled = File('${temp.path}/scaled_$name')
          ..writeAsBytesSync(exifJpeg);
        final frames = await withCleanImage(XFile(scaled.path), (clean) async {
          expectNoSecret(await clean.readAsBytes(), reason: name);
          return (await look(await clean.readAsBytes())).frames;
        });
        expect(frames, animated ? 3 : 1, reason: name);
      }
    });
  });

  group('相机', () {
    test('拍好的只留处理过的一份，插件写的原图和缩放图都删掉', () async {
      camera.shots.add(exifJpeg);
      final photo = (await PhotoCapture.take(uid))!;
      expect(files(), [photo.path]);
      expect(photo.path, contains('/${LocalContentCleaner.photoDir}/'));
      expect(latin1.decode(File(photo.path).readAsBytesSync()),
          isNot(contains('Secret')));
      expect(camera.options!.requestFullMetadata, isFalse, reason: '不碰相册');
      expect((camera.options!.maxWidth, camera.options!.imageQuality),
          (1920, 85));
      await photo.delete();
      expect(files(), isEmpty);
    });

    test('取消、各种打不开', () async {
      camera.shots.add(null);
      expect(await PhotoCapture.take(uid), isNull);
      for (final (code, problem) in [
        ('camera_access_denied', CameraProblem.denied),
        ('camera_access_restricted', CameraProblem.restricted),
        ('no_available_camera', CameraProblem.notFound),
        ('whatever', CameraProblem.failed),
      ]) {
        camera.error = PlatformException(code: code);
        await expectLater(
            PhotoCapture.take(uid),
            throwsA(isA<CameraException>()
                .having((e) => e.problem, 'problem', problem)));
      }
      camera
        ..error = null
        ..shots.add(Uint8List.fromList([1, 2, 3]));
      await expectLater(PhotoCapture.take(uid),
          throwsA(isA<CameraException>()));
      expect(files(), isEmpty, reason: '读不了的也不留');
    });

    test('拍照途中退出登录：照片不要了', () async {
      camera
        ..shots.add(exifJpeg)
        ..whileOpen = () => LocalContentCleaner.wipe('other_');
      expect(await PhotoCapture.take(uid), isNull);
      expect(files(), isEmpty);
    });

    test('安卓回收后取回自己拍的；别的账号的删掉；不是这里拍的不碰', () async {
      final settings = Hive.box(AppConfig.settingsBox);
      camera.lost = exifJpeg;
      expect(await PhotoCapture.recover(uid), isNull);
      expect(camera.lostQueries, 0, reason: '没有标记，可能是聊天页选的图');
      // 回收时标记还在
      camera
        ..shots.add(null)
        ..whileOpen = () async =>
            expect(settings.get('photo_capture_pending'), uid);
      await PhotoCapture.take(uid);
      expect(settings.get('photo_capture_pending'), isNull);

      await settings.put('photo_capture_pending', uid);
      final photo = (await PhotoCapture.recover(uid))!;
      expect(files(), [photo.path]);
      expect(await PhotoCapture.recover(uid), isNull, reason: '只取一次');

      await settings.put('photo_capture_pending', uid - 1);
      expect(await PhotoCapture.recover(uid), isNull);
      expect(files(), [photo.path]);
    });

    test('上次运行留下的照片启动时清掉，退出登录时也清掉', () async {
      final dir = Directory('${temp.path}/${LocalContentCleaner.photoDir}');
      File old() => File('${dir.path}/photo_old.jpg')
        ..createSync(recursive: true);
      old();
      await PhotoCapture.recover(uid);
      expect(files(), isEmpty);
      old();
      LocalContentCleaner.debugIsIOS = false;
      addTearDown(() => LocalContentCleaner.debugIsIOS = null);
      await LocalContentCleaner.deleteDecryptedFiles();
      expect(files(), isEmpty);
    });
  });

  group('发送', () {
    late ProviderContainer container;
    const toBob =
        (target: DetailTarget.chat(bob), name: '小林', avatar: null);
    const toCarol =
        (target: DetailTarget.chat(carol), name: '阿静', avatar: null);
    const toHikers =
        (target: DetailTarget.group(hikers), name: '爬山群', avatar: null);

    setUp(() {
      container = ProviderContainer(overrides: photoOverrides(messages));
      addTearDown(container.dispose);
      addTearDown(UnsentMessages.clear);
    });
    List<PhotoSend> state() => container.read(photoOutboxProvider);
    PhotoOutbox outbox() => container.read(photoOutboxProvider.notifier);
    bool settled() => state().every((s) => s.failed);

    Future<CapturedPhoto> shoot() async {
      camera.shots.add(exifJpeg);
      return (await PhotoCapture.take(uid))!;
    }

    Future<String> open(Sent m) =>
        people[m.to]!.openFrom(me.key, m.content);

    /// 只用给定的群密钥解开，绑定群、发送者和消息类型。
    Future<String> openGroup(Sent m, Uint8List key) async => (await decryptGroupV3(
          envelope: parseGroupV3(m.content),
          groupKey: key,
          groupKeyVersion: 1,
          expectedGroupId: hikers,
          expectedSenderId: uid,
          expectedMessageType: m.type,
        ))
            .plaintext;

    Completer<void>? stuck;

    /// 像应用被杀掉后重新启动：内存里的都没有了，照片和名单还在。
    Future<ProviderContainer> restart() async {
      await PhotoOutboxStore.idle;
      container.dispose();
      // 上传排的队是全局的，卡住的那次要让出来
      if (!(stuck?.isCompleted ?? true)) stuck!.completeError('被杀掉了');
      container = ProviderContainer(overrides: photoOverrides(messages));
      addTearDown(container.dispose);
      PhotoCapture.debugReset();
      await outbox().restore();
      await PhotoCapture.recover(uid);
      await PhotoOutboxStore.idle;
      return container;
    }

    Object? stored() => Hive.box('chat_local_state')
        .get('${prefixOf(uid)}unsent_photos');

    /// 发给两个人，小林的成功，阿静的卡在上传，这时应用被杀掉。
    Future<void> killedHalfway({String caption = ''}) async {
      final upload = stuck = Completer<void>();
      messages.onUpload = (n) => n == 1 ? Future.value() : upload.future;
      outbox().send(await shoot(), caption, [toBob, toCarol]);
      await until(() => messages.uploads.length == 2);
      await restart();
      messages.onUpload = null;
    }

    test('应用被杀掉：下次启动提示没发完的，只存编号；重试用同一个编号', () async {
      await killedHalfway(caption: '山顶');
      final left = state().single;
      expect((left.target, left.restored, left.canRetry, left.captionLost),
          (const DetailTarget.chat(carol), true, true, true));
      expect(files(), [left.path]);
      final saved = (stored() as List).single as Map;
      expect(saved.keys.toSet(),
          {'id', 'group', 'file', 'at', 'mid', 'image_sent', 'caption'});
      expect('$saved', isNot(contains('山顶')));
      expect('$saved', isNot(contains('阿静')));
      final mid = [
        for (final b in saved['mid'] as List)
          (b as int).toRadixString(16).padLeft(2, '0')
      ].join();
      messages.sent.clear();
      outbox().retry([left.id]);
      await until(() => state().isEmpty);
      expect([for (final m in messages.sent) (m.to, m.type, m.clientId)],
          [(carol, AppConfig.messageTypeImage, mid)]);
      await PhotoOutboxStore.idle;
      expect(stored(), isNull);
      expect(files(), isEmpty);
    });

    test('照片没了、过了 24 小时：只提示一次，不能重试，照片清掉', () async {
      for (final gone in [true, false]) {
        await killedHalfway();
        if (gone) {
          File(files().single).deleteSync();
        } else {
          final saved = Map.of((stored() as List).single as Map);
          saved['at'] = DateTime.now()
              .subtract(const Duration(hours: 24, minutes: 1))
              .millisecondsSinceEpoch;
          await Hive.box('chat_local_state')
              .put('${prefixOf(uid)}unsent_photos', [saved]);
        }
        await restart();
        final left = state().single;
        expect((left.restored, left.canRetry), (true, false));
        expect(files(), isEmpty);
        expect(stored(), isNull);
        final count = messages.sent.length;
        outbox().retry([left.id]);
        expect(state(), hasLength(1));
        outbox().discard([left.id]);
        expect(state(), isEmpty);
        expect(messages.sent, hasLength(count));
        await restart();
        expect(state(), isEmpty);
        messages.uploads.clear();
      }
    });

    test('只差说明文字时被杀掉：说明已经没有了，只提示', () async {
      messages.onSend = (m) => m.type == AppConfig.messageTypeText
          ? (stuck = Completer<void>()).future
          : Future.value();
      outbox().send(await shoot(), '山顶', [toBob]);
      await until(() => state().single.imageSent);
      await restart();
      final left = state().single;
      expect((left.imageSent, left.canRetry), (true, false));
      expect(files(), isEmpty);
    });

    test('断网失败：重新连上自动再试一次，只试一次', () async {
      var attempts = 0;
      messages.onUpload = (_) async {
        attempts++;
        throw Exception('断网');
      };
      final ws = WebSocketService()..resetForTest();
      addTearDown(ws.resetForTest);
      Future<void> reconnect() async {
        ws
          ..disconnect()
          ..beforeConnect = null
          ..channelFactory = (_) => _Channel();
        await ws.connect();
        expect(ws.isConnected, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }

      outbox().send(await shoot(), '', [toBob]);
      await until(settled);
      expect(attempts, 1);
      await reconnect();
      await until(settled);
      expect(attempts, 2);
      await reconnect();
      await until(settled);
      expect(attempts, 2, reason: '不会每次重连都重试');
      messages.onUpload = null;
      outbox().retry([state().single.id]);
      await until(() => state().isEmpty);
      ws.disconnect();
    });

    test('退出登录：失败的、正在发的、名单、照片马上都清掉', () async {
      final uploading = Completer<void>();
      addTearDown(uploading.complete);
      messages.onUpload = (n) =>
          n == 1 ? Future.error(Exception('断网')) : uploading.future;
      outbox().send(await shoot(), '山顶', [toBob, toCarol]);
      await until(() => state().first.failed && messages.uploads.length == 2);
      await PhotoOutboxStore.idle;
      expect(stored(), hasLength(2));
      signal.endSession(uid);
      expect(state(), isEmpty, reason: '不用等到下次登录');
      await PhotoOutboxStore.idle;
      await until(() => files().isEmpty);
      expect(stored(), isNull);
    });

    test('清理账号内容时名单也删掉，别的账号的留着', () async {
      final box = Hive.box('chat_local_state');
      await killedHalfway();
      await box.put('${prefixOf(1)}unsent_photos', stored());
      await ChatLocalState(account: prefixOf(uid)).clearPinned();
      expect(stored(), isNull);
      expect(box.get('${prefixOf(1)}unsent_photos'), isNotNull);
      await box.delete('${prefixOf(1)}unsent_photos');
    });

    test('等响应时换了账号：不更新别人的列表，也不接着发说明', () async {
      final list = _Recorder(messages);
      container = ProviderContainer(overrides: [
        ...photoOverrides(messages),
        conversationsProvider.overrideWith((ref) => list),
      ]);
      addTearDown(container.dispose);
      container.listen(conversationsProvider, (_, __) {});
      final responding = Completer<void>();
      messages.onSend = (_) => responding.future;
      var asked = false;
      messages.onSend = (_) {
        asked = true;
        return responding.future;
      };
      outbox().send(await shoot(), '山顶', [toBob]);
      await until(() => asked);
      signal.endSession(uid);
      final other = uid + 5000;
      await openMemoryBox(MessageIdLedger.boxName(prefixOf(other)));
      await keys.put(
          '${prefixOf(other)}local_keypair', await me.storedJson());
      await signal.initialize(
          userId: other, deviceId: AppConfig.defaultDeviceId);
      await Hive.box(AppConfig.userBox).put('user_id', other);
      responding.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(list.sent, 0);
      expect([for (final m in messages.sent) m.type],
          [AppConfig.messageTypeImage]);
      expect(state(), isEmpty);
    });

    test('发完清掉解码缓存', () async {
      messages.onUpload = (_) async => throw Exception('断网');
      final photo = await shoot();
      outbox().send(photo, '', [toBob]);
      await until(settled);
      final keys = <ImageProvider>[
        FileImage(File(photo.path)),
        ResizeImage(FileImage(File(photo.path)), width: kPendingPhotoWidth),
      ];
      final cache = PaintingBinding.instance.imageCache;
      for (final image in keys) {
        final loaded = Completer<void>();
        image.resolve(ImageConfiguration.empty).addListener(
            ImageStreamListener((_, __) => loaded.complete()));
        await loaded.future;
      }
      expect(cache.currentSize, 2);
      outbox().discard([state().single.id]);
      await until(() => cache.currentSize == 0);
    });

    test('发给几个会话：各自加密、各用各的附件密钥，照片在前说明在后', () async {
      final photo = await shoot();
      outbox().send(photo, ' 山顶 ', [toBob, toCarol, toHikers]);
      expect(state(), hasLength(3), reason: '马上就有占位');
      await until(() => state().isEmpty);
      expect(messages.uploads, hasLength(3));
      final fileKeys = <String>{};
      void checkPhoto(String content) {
        final payload = jsonDecode(content) as Map;
        expect(payload['name'], isNot(contains('scaled')));
        fileKeys.add(payload['file_key'] as String);
        final plain = FileCryptoService().decryptBytes(
            messages.stored[payload['url']]!,
            payload['file_key'] as String,
            payload['file_iv'] as String);
        expect(plain, stripPhotoMetadata(exifJpeg));
      }

      for (final id in [bob, carol]) {
        final mine = [for (final m in messages.sent) if (m.to == id) m];
        expect([for (final m in mine) m.type],
            [AppConfig.messageTypeImage, AppConfig.messageTypeText]);
        checkPhoto(await open(mine[0]));
        expect(await open(mine[1]), '山顶');
      }
      final toGroup = [for (final m in messages.sent) if (m.group) m];
      expect([for (final m in toGroup) m.type],
          [AppConfig.messageTypeImage, AppConfig.messageTypeText]);
      checkPhoto(await openGroup(toGroup[0], groupKey));
      expect(await openGroup(toGroup[1], groupKey), '山顶');
      await expectLater(openGroup(toGroup[0], Uint8List(32)), throwsA(isA<E2eeAuthenticationException>()),
          reason: '别的密钥解不开');
      expect(fileKeys, hasLength(3), reason: '每个会话的附件密钥都不同');
      expect(files(), isEmpty, reason: '都发完才删照片');
    });

    test('一个失败：只剩他，照片留着；重试用同一个编号，不重新上传', () async {
      var fail = true;
      String? firstId;
      messages.onSend = (m) async {
        if (m.to != carol || !fail) return;
        firstId = m.clientId;
        throw Exception('断网');
      };
      final photo = await shoot();
      outbox().send(photo, '', [toBob, toCarol]);
      await until(() => state().length == 1 && settled());
      expect((state().single.name, state().single.error), ('阿静', '断网'));
      expect([for (final m in messages.sent) m.to], [bob]);
      expect(files(), [photo.path]);

      fail = false;
      outbox()
        ..retry([state().single.id])
        ..retry([state().single.id]); // 连点两下
      await until(() => state().isEmpty);
      expect([for (final m in messages.sent) m.to], [bob, carol]);
      expect(messages.sent.last.clientId, firstId);
      expect(messages.uploads, hasLength(2));
      expect(files(), isEmpty);
    });

    test('只有说明没发出去：重试不会再发一遍照片', () async {
      var fail = true;
      messages.onSend = (m) async {
        if (fail && m.type == AppConfig.messageTypeText) throw Exception('断网');
      };
      outbox().send(await shoot(), '山顶', [toBob]);
      await until(settled);
      expect(state().single.imageSent, isTrue);
      fail = false;
      outbox().retry([state().single.id]);
      await until(() => state().isEmpty);
      expect([for (final m in messages.sent) m.type],
          [AppConfig.messageTypeImage, AppConfig.messageTypeText]);
    });

    test('没收到响应但已经同步回来：算发成功', () async {
      messages.onSend = (m) async {
        if (m.type != AppConfig.messageTypeImage) return;
        UnsentMessages.onReceived(uid, messageKey: 'x-c-${m.clientId}');
        throw Exception('超时');
      };
      outbox().send(await shoot(), '山顶', [toBob]);
      await until(() => state().isEmpty);
      expect([for (final m in messages.sent) m.type],
          [AppConfig.messageTypeText]);
    });

    test('失败之后才同步到：失败提示自己收起', () async {
      late String id;
      messages.onSend = (m) async {
        id = m.clientId!;
        throw Exception('超时');
      };
      outbox().send(await shoot(), '', [toBob]);
      await until(settled);
      UnsentMessages.onReceived(uid, messageKey: 'x-c-$id');
      await until(() => state().isEmpty);
      expect(files(), isEmpty);
    });

    test('放弃失败的：照片删掉', () async {
      messages.onUpload = (_) async => throw Exception('断网');
      outbox().send(await shoot(), '', [toBob, toCarol]);
      await until(() => state().length == 2 && settled());
      outbox().discard([state().first.id]);
      expect(files(), hasLength(1), reason: '还有一个没处理');
      outbox().discard([state().single.id]);
      await until(() => files().isEmpty);
      expect(state(), isEmpty);
      expect(messages.sent, isEmpty);
    });

    test('公钥变了、没有群密钥、身份只读：不上传也不发', () async {
      source.current[bob] = (await Person.create()).key.base64;
      await signal.contactKeys.refresh(bob);
      expect(signal.contactKeys.stateOf(bob).blocked, isTrue);
      outbox().send(await shoot(), '', [
        toBob,
        (target: const DetailTarget.group(keyless), name: '新群', avatar: null),
      ]);
      await until(settled);
      expect([for (final s in state()) s.error],
          [t.t('contact_key_changed_error'), t.t('photo_group_no_key')]);
      outbox().discard([for (final s in state()) s.id]);

      await makeReadOnly(uid);
      outbox().send(await shoot(), '', [toCarol, toHikers]);
      await until(() => state().length == 2 && settled());
      expect({for (final s in state()) s.error}, {t.t('identity_read_only')});
      expect(messages.uploads, isEmpty);
      expect(messages.sent, isEmpty);
    });

    test('上传之后公钥才变：加密入口照样拦下', () async {
      messages.onUpload = (_) async {
        source.current[bob] = (await Person.create()).key.base64;
        await signal.contactKeys.refresh(bob);
      };
      outbox().send(await shoot(), '', [toBob]);
      await until(settled);
      expect(state().single.error, t.t('contact_key_changed_error'));
      expect(messages.uploads, hasLength(1));
      expect(messages.sent, isEmpty);
    });

    test('上传途中退出登录：不再发，照片删掉', () async {
      final uploading = Completer<void>();
      messages.onUpload = (_) => uploading.future;
      outbox().send(await shoot(), '山顶', [toBob, toHikers]);
      await until(() => messages.uploads.isNotEmpty);
      signal.endSession(uid);
      uploading.complete();
      await until(() => state().isEmpty);
      expect(messages.sent, isEmpty);
      expect(messages.uploads, hasLength(1));
      await until(() => files().isEmpty);
    });
  });

  group('界面', () {
    Future<void> settle(WidgetTester tester, [int times = 12]) async {
      for (var i = 0; i < times; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    Future<void> show(WidgetTester tester,
        {Size size = const Size(390, 844),
        double scale = 1,
        ThemeData? theme}) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(ProviderScope(
        overrides: photoOverrides(messages),
        child: MaterialApp(
            navigatorKey: navigatorKey,
            navigatorObservers: [appRouteStack],
            theme: theme ?? AppSkin.classicBlueTheme(),
            home: const ConversationsTab()),
      ));
      await settle(tester);
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(seconds: 10));
      }
    }

    final cameraButton = find.byTooltip(t.t('take_photo'));
    final send = find.byTooltip(t.t('photo_send'));

    Future<void> tap(WidgetTester tester, Finder finder) async {
      await tester.tap(finder);
      await settle(tester);
    }

    /// 存照片要读写好几次文件，等到出来为止。
    Future<void> waitFor(WidgetTester tester, Finder finder) async {
      for (var i = 0; i < 20 && finder.evaluate().isEmpty; i++) {
        await settle(tester, 4);
      }
      await settle(tester);
    }

    /// 点相机，看过说明，到预览页。
    Future<void> shoot(WidgetTester tester) async {
      camera.shots.add(exifJpeg);
      await tap(tester, cameraButton);
      final intro = find.text(t.t('photo_intro_confirm'));
      if (intro.evaluate().isNotEmpty) await tap(tester, intro);
      await waitFor(tester, find.byType(PhotoPreviewScreen));
      expect(find.byType(PhotoPreviewScreen), findsOneWidget);
    }

    Finder person(String name) => find.ancestor(
        of: find.descendant(
            of: find.byType(PhotoRecipientsScreen), matching: find.text(name)),
        matching: find.byType(TgPersonRow));

    for (final group in [false, true]) {
      testWidgets('${group ? '群聊' : '私聊'}页：拍照、选图、几张一起发都不带定位，选文件发原文件',
          (tester) async {
        await show(tester);
        openChatRoute<void>(navigatorKey.currentContext,
            target: group
                ? const DetailTarget.group(hikers)
                : const DetailTarget.chat(bob),
            builder: (_) => group
                ? const GroupChatScreen(groupId: hikers)
                : const ChatScreen(
                    conversationId: bob, contactId: bob, contactName: '小林'));
        await settle(tester, 20);
        Future<void> attach(String label) async {
          final count = messages.sent.length;
          await tap(tester, find.byIcon(Icons.attach_file_rounded));
          await tap(tester, find.text(t.t(label)));
          for (var i = 0; i < 20 && messages.sent.length == count; i++) {
            await settle(tester, 4);
          }
          await settle(tester);
          expect(messages.sent, hasLength(count + 1), reason: label);
        }

        String put(String name, Uint8List bytes) =>
            (File('${temp.path}/$name')..writeAsBytesSync(bytes)).path;
        camera.shots.add(exifJpeg);
        await attach('take_photo');
        for (final (name, bytes) in [
          ('b.png', gpsPng),
          ('c.heic', gpsHeic),
          ('d.gif', taggedGif),
        ]) {
          camera.picked = put(name, bytes);
          await attach('pick_from_gallery');
        }
        expect(camera.sources, [
          ImageSource.camera,
          for (var i = 0; i < 3; i++) ImageSource.gallery
        ]);
        // Mac 的拖放、粘贴确认之后都交给它
        final page = tester.state(
            find.byType(group ? GroupChatScreen : ChatScreen)) as dynamic;
        var done = false;
        (page.sendLocalFiles([
          put('e.JPG', exifJpeg),
          put('f.webp', gpsWebp),
          put('g.HEIC', gpsHeic),
        ]) as Future<void>)
            .then((_) => done = true);
        for (var i = 0; i < 30 && !done; i++) {
          await settle(tester, 4);
        }
        expect(done, isTrue);
        expect({for (final m in messages.sent) m.type},
            {AppConfig.messageTypeImage});
        expect([for (final u in messages.uploaded.skip(1)) u.name],
            ['b.png', 'c.png', 'd.gif', 'e.JPG', 'f.webp', 'g.png']);
        for (final u in messages.uploaded) {
          expect(latin1.decode(u.bytes), isNot(contains('Secret')),
              reason: u.name);
          if (u.name.endsWith('.gif')) continue;
          final image = await tester.runAsync(() async =>
              (await (await ui.instantiateImageCodec(u.bytes)).getNextFrame())
                  .image);
          // PNG 的方向标记由显示的一方决定认不认，与原图一致即可
          if (u.name != 'b.png') {
            expect(image!.height, greaterThan(image.width), reason: u.name);
          }
        }
        expect(Directory('${temp.path}/${LocalContentCleaner.imageDir}')
            .listSync(), isEmpty, reason: '副本用完就删');

        // 作为文件发送：原样
        FilePicker.platform = FakeFilePicker(put('h.jpg', exifJpeg));
        await attach('attach_file');
        expect(messages.sent.last.type, AppConfig.messageTypeFile);
        expect(messages.uploaded.last.bytes, exifJpeg);

        // 读不懂的：提示，不发
        final count = messages.uploads.length;
        camera.picked = put('i.png', Uint8List.fromList([1, 2, 3]));
        await tap(tester, find.byIcon(Icons.attach_file_rounded));
        await tap(tester, find.text(t.t('pick_from_gallery')));
        await settle(tester, 20);
        expect(find.textContaining(t.t('image_unreadable')), findsOneWidget);
        expect(messages.uploads, hasLength(count));
        await close(tester);
      });
    }

    testWidgets('相机按钮在「+」左边、一样大、间距 12，标题居中；电脑没有', (tester) async {
      for (final (size, scale) in [
        (const Size(375, 667), 1.0),
        (const Size(320, 568), 2.0),
      ]) {
        await show(tester, size: size, scale: scale);
        final photo = tester.getRect(find.widgetWithIcon(
            TgButton, Icons.photo_camera_outlined));
        final write =
            tester.getRect(find.widgetWithIcon(TgButton, Icons.add_rounded));
        expect(photo.size, const Size(Tg.button, Tg.button));
        expect(write.left - photo.right, 12);
        expect(write.right, size.width - Tg.side);
        final title = find.descendant(
            of: find.byType(TgHeader), matching: find.text(t.t('tab_chats')));
        expect(tester.getCenter(title).dx, closeTo(size.width / 2, 1));
        expect(tester.takeException(), isNull);
        await close(tester);
      }
      DesktopLayout.debugOverride = true;
      await show(tester, size: const Size(1100, 720));
      expect(find.byIcon(Icons.photo_camera_outlined), findsNothing);
      expect(find.byIcon(Icons.edit_square), findsOneWidget);
      await close(tester);
      DesktopLayout.debugOverride = null;
    });

    testWidgets('通话中、不同意说明、取消拍照：都不进预览；没有权限引导去设置', (tester) async {
      await show(tester);
      photoCallActive = () => true;
      await tap(tester, cameraButton);
      expect(find.text(t.t('photo_in_call')), findsOneWidget);
      photoCallActive = () => false;

      await tap(tester, cameraButton);
      expect(find.text(t.t('photo_intro_body')), findsOneWidget);
      await tap(tester, find.text(t.t('cancel')));
      expect(camera.opened, 0, reason: '没同意之前不开相机');

      camera.shots.add(null);
      await tap(tester, cameraButton);
      await tap(tester, find.text(t.t('photo_intro_confirm')));
      expect(camera.opened, 1);
      expect(find.byType(PhotoPreviewScreen), findsNothing);

      var settings = 0;
      openPhotoSettings = () async => ++settings > 0;
      camera.error = PlatformException(code: 'camera_access_denied');
      await tap(tester, cameraButton);
      expect(find.text(t.t('photo_intro_body')), findsNothing,
          reason: '说明只出现一次');
      await tap(tester, find.text(t.t('call_open_settings')));
      expect(settings, 1);
      expect(find.byType(PhotoPreviewScreen), findsNothing);
      await close(tester);
    });

    testWidgets('重拍换掉旧的，取消重拍保留；关掉预览照片就删掉', (tester) async {
      await show(tester);
      await shoot(tester);
      final first = files().single;
      camera.shots.add(null);
      await tap(tester, find.text(t.t('photo_retake')));
      expect(files(), [first]);
      camera.shots.add(exifJpeg);
      await tap(tester, find.text(t.t('photo_retake')));
      expect(files().single, isNot(first));
      await tap(tester, find.byTooltip(t.t('close')));
      expect(find.byType(PhotoPreviewScreen), findsNothing);
      expect(files(), isEmpty);
      expect(messages.uploads, isEmpty);
      await close(tester);
    });

    testWidgets('选人：不能发的不可选并说明，可搜索，最多十个', (tester) async {
      FakeFriends.list = [
        ...FakeFriends.list,
        for (var i = 0; i < 12; i++) FakeFriends.friend(1000 + i, '同学$i'),
      ];
      source.current[erin] = people[dave]!.key.base64;
      await tester.runAsync(() => signal.contactKeys.refresh(erin));
      await show(tester, size: const Size(390, 2400));
      await shoot(tester);
      await tap(tester, send);
      for (final (name, reason) in [
        ('老周', 'photo_blocked'),
        ('路人', 'photo_not_friend'),
        ('小满', 'group_key_changed_member'),
        ('新加入的群', 'photo_group_no_key'),
      ]) {
        final row = tester.widget<TgPersonRow>(person(name).first);
        expect((row.enabled, row.onTap, row.subtitle), (false, null, t.t(reason)),
            reason: name);
      }
      for (final name in ['小林', '爬山群', '阿静']) {
        expect(person(name), findsOneWidget, reason: '最近里有的下面不再出现：$name');
      }
      expect(tester.getTopLeft(person('小林')).dy,
          lessThan(tester.getTopLeft(find.text(t.t('photo_friends'))).dy));
      expect(tester.getTopLeft(person('阿静')).dy,
          greaterThan(tester.getTopLeft(find.text(t.t('photo_friends'))).dy));
      await tap(tester, person('小林'));
      expect(tester.widget<TgPersonRow>(person('小林')).checked, isTrue);
      for (var i = 0; i < 9; i++) {
        await tester.tap(person('同学$i'));
        await tester.pump();
      }
      expect(find.text('10/10'), findsOneWidget);
      expect(tester.widget<TgPersonRow>(person('同学10')).enabled, isFalse);
      await tap(tester, person('同学0'));
      expect(tester.widget<TgPersonRow>(person('同学10')).enabled, isTrue);
      await tester.enterText(
          find.descendant(
              of: find.byType(PhotoRecipientsScreen),
              matching: find.byType(TextField)),
          '爬山');
      await settle(tester);
      expect(person('爬山群'), findsOneWidget);
      expect(person('小林'), findsNothing);
      expect(find.text('9/10'), findsOneWidget, reason: '搜索不影响已选的');
      // 关掉选人回到预览，照片还在
      await tap(tester, find.byTooltip(t.t('close')).last);
      expect(find.byType(PhotoRecipientsScreen), findsNothing);
      expect(files(), hasLength(1));
      await close(tester);
    });

    testWidgets('发给多人：回到列表，看得到进度；失败说明是谁，可以重试', (tester) async {
      final uploading = Completer<void>();
      messages
        ..onUpload = ((_) => uploading.future)
        ..onSend = (m) async {
          if (m.to == carol) throw Exception('断网');
        };
      await show(tester);
      await shoot(tester);
      await tester.enterText(find.byType(TextField), '山顶');
      await tap(tester, send);
      await tap(tester, person('小林').first);
      await tap(tester, person('阿静').first);
      await tap(tester, send.last);
      expect(find.byType(PhotoPreviewScreen), findsNothing);
      expect(find.byType(ChatScreen), findsNothing);
      expect(
          find.text(t.t('photo_sending_many').replaceAll('{count}', '2')),
          findsOneWidget);
      expect(find.text(t.t('photo_sending_to').replaceAll('{names}', '小林、阿静')),
          findsOneWidget);
      messages.progress!(1, 2);
      await tester.pump();
      expect(find.text(t.t('photo_row_sending').replaceAll('{percent}', '50')),
          findsOneWidget, reason: '小林那一行');
      uploading.complete();
      await settle(tester);
      expect(find.text(t.t('photo_failed_to').replaceAll('{names}', '阿静')),
          findsOneWidget);
      messages.onSend = null;
      await tap(tester, find.text(t.t('retry')));
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect([for (final m in messages.sent) m.to],
          [bob, bob, carol, carol]);
      expect(files(), isEmpty);
      await close(tester);
    });

    testWidgets('失败之后来了新消息：那一行显示新消息，失败还在顶部条里', (tester) async {
      messages.onUpload = (_) async => throw Exception('断网');
      await show(tester);
      await shoot(tester);
      await tap(tester, send);
      await tap(tester, person('小林').first);
      await tap(tester, person('阿静').first);
      await tap(tester, send.last);
      await settle(tester, 20);
      final failed = find.text(t.t('photo_row_failed'));
      expect(failed, findsOneWidget);
      ProviderScope.containerOf(tester.element(find.byType(ConversationsTab)))
          .read(conversationsProvider.notifier)
          .onNewMessage(
              fromUserId: bob,
              lastMessage: '在吗',
              timestamp:
                  DateTime(2026, 3, 1, 13).millisecondsSinceEpoch ~/ 1000);
      await settle(tester);
      expect(failed, findsNothing);
      expect(find.text('在吗'), findsOneWidget);
      expect(
          find.text(t.t('photo_failed_to').replaceAll('{names}', '小林、阿静')),
          findsOneWidget);
      await close(tester);
    });

    testWidgets('启动时提示上次没发完的：写明是谁，点知道了就清掉', (tester) async {
      await tester.runAsync(() async {
        Directory('${temp.path}/${LocalContentCleaner.photoDir}').createSync();
        File('${temp.path}/${LocalContentCleaner.photoDir}/photo_a.jpg')
            .writeAsBytesSync(stripPhotoMetadata(exifJpeg));
        await PhotoOutboxStore.save(
            prefixOf(uid),
            () => [
                  for (final (id, group) in [(carol, false), (hikers, true)])
                    UnsentPhoto(
                        id: id,
                        isGroup: group,
                        file: 'photo_a.jpg',
                        at: DateTime.now(),
                        mid: Uint8List(16)..[0] = id ~/ 4)
                ]);
      });
      await show(tester);
      final notice = find.text(t
          .t('photo_left_over')
          .replaceAll('{count}', '2')
          .replaceAll('{names}', '阿静、爬山群'));
      await waitFor(tester, notice);
      expect(notice, findsOneWidget);
      expect(find.text(t.t('retry')), findsOneWidget);
      expect(files(), hasLength(1), reason: '还能重试，不能当垃圾清掉');
      await tap(tester, find.text(t.t('photo_got_it')));
      await settle(tester);
      expect(notice, findsNothing);
      expect(files(), isEmpty);
      expect(messages.sent, isEmpty);
      await close(tester);
    });

    testWidgets('接听来电时收起系统相机；拨出时不用', (tester) async {
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('secure_chat/push'), (call) async {
        calls.add(call.method);
        return null;
      });
      await tester.pumpWidget(MaterialApp(
          navigatorKey: navigatorKey, home: const SizedBox()));
      for (final outgoing in [true, false]) {
        unawaited(pushCallScreen(
            navigatorKey.currentState!,
            CallTarget(
                contactId: bob, contactName: '小林', isOutgoing: outgoing)));
        expect(calls.contains('dismissCamera'), !outgoing);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('发给一个人：直接进聊天看到占位，中途退出照样发完', (tester) async {
      final uploading = Completer<void>();
      messages.onUpload = (_) => uploading.future;
      await show(tester);
      await shoot(tester);
      await tap(tester, send);
      await tap(tester, person('小林').first);
      await tap(tester, send.last);
      expect(
          tester.widget<ChatScreen>(find.byType(ChatScreen)).conversationId, bob);
      final pending = find.descendant(
          of: find.byType(PendingPhotos),
          matching: find.byType(CircularProgressIndicator));
      expect(pending, findsOneWidget);
      expect(tester.getCenter(pending).dx, greaterThan(300), reason: '靠右');
      navigatorKey.currentState!.pop();
      await settle(tester);
      expect(find.byType(ChatScreen), findsNothing);
      expect(messages.sent, isEmpty);
      uploading.complete();
      await settle(tester);
      expect([for (final m in messages.sent) m.to], [bob]);
      expect(files(), isEmpty);
      await close(tester);
    });

    testWidgets('还没有会话的好友：发出去之后换成带会话的聊天页', (tester) async {
      await show(tester);
      await shoot(tester);
      await tap(tester, send);
      await tap(tester, person('阿静').first);
      messages.onSend = (_) async => messages.conversations = [
            ...messages.conversations,
            chatWith(carol, '阿静', '[图片]', 40),
          ];
      final uploading = Completer<void>();
      messages.onUpload = (_) => uploading.future;
      await tap(tester, send.last);
      expect(tester.widget<ChatScreen>(find.byType(ChatScreen)).conversationId,
          isNull);
      uploading.complete();
      await settle(tester, 20);
      expect(tester.widget<ChatScreen>(find.byType(ChatScreen)).conversationId,
          carol);
      await close(tester);
    });

    testWidgets('安卓回收后回到列表：接着预览；来电时等电话结束', (tester) async {
      camera.lost = exifJpeg;
      await tester.runAsync(() =>
          Hive.box(AppConfig.settingsBox).put('photo_capture_pending', uid));
      var calling = true;
      photoCallActive = () => calling;
      await show(tester);
      expect(find.byType(PhotoPreviewScreen), findsNothing);
      calling = false;
      await waitFor(tester, find.byType(PhotoPreviewScreen));
      expect(find.byType(PhotoPreviewScreen), findsOneWidget);
      await close(tester);
    });
  });
}
