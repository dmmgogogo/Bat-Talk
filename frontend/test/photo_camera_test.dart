// 聊天列表拍照：去掉拍摄信息、权限、预览重拍、选人限制、后台发送、部分失败重试、临时文件清理。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart' show navigatorKey;
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/photo_outbox_provider.dart';
import 'package:bat_talk/services/local_content_cleaner.dart';
import 'package:bat_talk/services/local_store.dart';
import 'package:bat_talk/services/message_id_ledger.dart';
import 'package:bat_talk/services/photo_capture.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/unsent_messages.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/route_stack.dart';
import 'package:bat_talk/ui/screens/camera/photo_flow.dart';
import 'package:bat_talk/ui/screens/camera/photo_preview_screen.dart';
import 'package:bat_talk/ui/screens/camera/photo_recipients_screen.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/home/conversations_tab.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/tg_metrics.dart';
import 'package:bat_talk/ui/widgets/photo_sending.dart';
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:bat_talk/utils/photo_metadata.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
// ignore: depend_on_referenced_packages
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'contact_key_test_helpers.dart';
import 'photo_test_helpers.dart';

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

    test('发给几个会话：各自加密、各用各的附件密钥，照片在前说明在后', () async {
      final photo = await shoot();
      outbox().send(photo, ' 山顶 ', [toBob, toCarol, toHikers]);
      expect(state(), hasLength(3), reason: '马上就有占位');
      await until(() => state().isEmpty);
      expect(messages.uploads, hasLength(3));
      final fileKeys = <String>{};
      for (final id in [bob, carol]) {
        final mine = [for (final m in messages.sent) if (m.to == id) m];
        expect([for (final m in mine) m.type],
            [AppConfig.messageTypeImage, AppConfig.messageTypeText]);
        final payload = jsonDecode(await open(mine[0])) as Map;
        fileKeys.add(payload['file_key'] as String);
        expect(payload['name'], isNot(contains('scaled')));
        expect(await open(mine[1]), '山顶');
      }
      expect(fileKeys, hasLength(2));
      expect([for (final m in messages.sent) if (m.group) m.type],
          [AppConfig.messageTypeImage, AppConfig.messageTypeText]);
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

    testWidgets('相机按钮在写按钮左边、一样大、间距 12，标题居中；电脑没有', (tester) async {
      for (final (size, scale) in [
        (const Size(375, 667), 1.0),
        (const Size(320, 568), 2.0),
      ]) {
        await show(tester, size: size, scale: scale);
        final photo = tester.getRect(find.widgetWithIcon(
            TgButton, Icons.photo_camera_outlined));
        final write =
            tester.getRect(find.widgetWithIcon(TgButton, Icons.edit_square));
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
