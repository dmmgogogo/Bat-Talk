// 授权两端的页面、登录设备列表（多端规格 2.3、6.5、9.2）。
import 'dart:async';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/device_service.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/pairing/pairing_api.dart';
import 'package:bat_talk/services/pairing/pairing_codec.dart';
import 'package:bat_talk/services/pairing/pairing_receiver.dart';
import 'package:bat_talk/services/pairing/pairing_sender.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/auth/key_gate_screen.dart';
import 'package:bat_talk/ui/screens/auth/reset_identity_screen.dart';
import 'package:bat_talk/ui/screens/devices/device_list_screen.dart';
import 'package:bat_talk/ui/screens/devices/pairing_authorize_screen.dart';
import 'package:bat_talk/ui/screens/devices/pairing_request_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:flutter/cupertino.dart' show CupertinoAlertDialog, CupertinoDialogAction;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'contact_key_test_helpers.dart';
import 'pairing_test_helpers.dart';

const _uid = 9300;

class _FakeListApi extends DeviceListApi {
  _FakeListApi(this.devices);
  List<LoginDevice> devices;
  bool fail = false;

  /// 下线到这一台时失败。
  String? failAt;
  final List<String> removed = [];

  @override
  Future<List<LoginDevice>> list() async =>
      fail ? throw Exception('offline') : devices;

  @override
  Future<void> remove(String deviceId) async {
    if (fail || deviceId == failAt) throw Exception('offline');
    removed.add(deviceId);
    devices = [for (final d in devices) if (d.deviceId != deviceId) d];
  }
}

LoginDevice _device(String id,
        {String name = 'iPhone (iOS 26.1)',
        bool current = false,
        bool legacy = false,
        bool authorized = true,
        bool? online}) =>
    LoginDevice.fromJson({
      'device_id': id,
      'device_name': name,
      'device_type': 'ios',
      'is_current': current,
      'is_online': online ?? current,
      'is_legacy': legacy,
      'authorized': authorized,
      'last_seen_at': legacy ? null : '2026-12-22T09:00:00Z',
    });

void main() {
  late Box keys, settings;
  late DateTime clock;
  late FakePairingServer server;
  late FakePairingLocal oldLocal, newLocal;
  late Person me;
  String? clipboard;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('device_screens')).path);
    keys = await openMemoryBox(AppConfig.keysBox);
    settings = await openMemoryBox(AppConfig.settingsBox);
    await openMemoryBox(AppConfig.userBox);
    await openMemoryBox(AppConfig.sessionsBox);
    me = await Person.create();
  });

  setUp(() async {
    clock = DateTime(2026, 12, 22, 12);
    clipboard = null;
    await keys.clear();
    await settings.put('app_language', 'zh');
    await SignalProtocolService()
        .initialize(userId: _uid, deviceId: AppConfig.defaultDeviceId);
    final priv = Uint8List.fromList(await me.pair.extractPrivateKeyBytes());
    server = FakePairingServer(() => clock);
    oldLocal = FakePairingLocal(
        uid: _uid,
        payload: () => PairingPayload(
                userId: _uid,
                privateKey: Uint8List.fromList(priv),
                publicKey: me.key.bytes,
                groups: const [],
                records: const {
                  'identity_records': <String, dynamic>{},
                  'ikr_version': 0,
                  'ikr_hash': '',
                }));
    newLocal = FakePairingLocal(uid: _uid, fingerprint: me.fp);
    mockPlugins();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = (call.arguments as Map)['text'] as String;
      }
      return call.method == 'Clipboard.getData' ? {'text': clipboard} : null;
    });
  });

  PairingReceiver newReceiver() =>
      PairingReceiver(api: server, local: newLocal, now: () => clock);
  PairingSender newSender() =>
      PairingSender(api: server, local: oldLocal, now: () => clock);

  Future<void> show(WidgetTester tester, Widget screen,
      {ThemeData? theme}) async {
    IdentityKeyGate.debugResetQueue(); // 要在用例的假时钟里重置
    tester.view.physicalSize = const Size(375, 667);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      child: MaterialApp(
        theme: theme ?? AppSkin.classicBlueTheme(),
        home: screen,
        routes: {'/home': (_) => const Text('HOME')},
      ),
    ));
    await tester.pump(const Duration(milliseconds: 10));
  }

  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(done(), isTrue);
    await tester.pump();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.ensureVisible(find.text(label));
    await tester.tap(find.text(label));
    await tester.pump(const Duration(milliseconds: 10));
  }

  bool shown(String text) => find.text(text).evaluate().isNotEmpty;

  // 换成空页面，定时器随页面一起结束
  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 10));
  }

  group('新设备', () {
    testWidgets('显示二维码；切后台作废，回来是新码；下拉通知中心不影响', (tester) async {
      final receiver = newReceiver();
      await show(tester, PairingRequestScreen(receiver: receiver));
      await until(tester, () => find.byType(QrImageView).evaluate().isNotEmpty);
      final first = receiver.qr;
      await tap(tester, 'DEBUG_PAIR_COPY');
      expect(clipboard, first);
      tester.binding
        ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
        ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(receiver.qr, first);
      backgroundAndResume(tester);
      await until(tester, () => receiver.qr != null);
      expect(receiver.qr, isNot(first));
      await close(tester);
      expect(server.sessions, isEmpty, reason: '离开页面后会话作废');
    });

    Future<(PairingReceiver, PairingSender)> toCode(WidgetTester tester) async {
      final receiver = newReceiver(), sender = newSender();
      addTearDown(sender.dispose);
      await show(tester, PairingRequestScreen(receiver: receiver));
      await until(tester, () => receiver.qr != null);
      unawaited(sender.onScanned(receiver.qr!));
      await until(tester, () => sender.stage == PairingSenderStage.confirm);
      unawaited(sender.authorize());
      await until(tester, () => sender.shortCode != null);
      expect(shown('输入配对码'), isTrue);
      expect(find.text(sender.shortCode!), findsNothing,
          reason: '新设备不显示短码');
      return (receiver, sender);
    }

    testWidgets('输入时切后台不作废；位数不对不算；输错即作废', (tester) async {
      final (receiver, sender) = await toCode(tester);
      backgroundAndResume(tester);
      expect(receiver.stage, PairingReceiverStage.enterCode);
      await tester.enterText(find.byType(TextField), '123');
      await tap(tester, '确定');
      expect(shown('请输入 6 位数字'), isTrue);
      final code = sender.shortCode == '000000' ? '000001' : '000000';
      await tester.enterText(find.byType(TextField), code);
      await tap(tester, '确定');
      expect(shown('配对码不正确，本次授权已作废，请重新开始'), isTrue);
      expect(newLocal.imports, 0);
      await tap(tester, '重新开始');
      await until(tester, () => receiver.qr != null);
      await close(tester);
      sender.restart();
    });

    testWidgets('短码正确：写入后离开闸门进首页，旧设备收到确认', (tester) async {
      newLocal.onImport = () async => keys.put(
          '${prefixOf(_uid)}local_keypair', await me.storedJson());
      final (_, sender) = await toCode(tester);
      await tester.enterText(find.byType(TextField), sender.shortCode!);
      await tap(tester, '确定');
      await until(tester, () => shown('HOME'));
      await until(tester, () => sender.stage == PairingSenderStage.done);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 10));
      }
    });

    testWidgets('钥已写入但没换成正式会话：去验证页，不提示已授权', (tester) async {
      final user = Hive.box(AppConfig.userBox);
      await tester.runAsync(() => user.putAll({
            'token': 'pending-token-of-this-test',
            'user_id': _uid,
            'auth_state': 'pending',
          }));
      addTearDown(() => user.clear());
      newLocal.onImport = () async => keys.put(
          '${prefixOf(_uid)}local_keypair', await me.storedJson());
      final (_, sender) = await toCode(tester);
      await tester.enterText(find.byType(TextField), sender.shortCode!);
      await tap(tester, '确定');
      await until(
          tester, () => find.byType(VerifyDeviceScreen).evaluate().isNotEmpty);
      expect(shown('这台设备已授权'), isFalse);
      await until(tester, () => sender.stage == PairingSenderStage.done);
      await close(tester);
    });

    testWidgets('换会话时出错：可以重试，也可以退出登录', (tester) async {
      // 假的导入没有写钥，completeMigration 会抛异常
      final (_, sender) = await toCode(tester);
      await tester.enterText(find.byType(TextField), sender.shortCode!);
      await tap(tester, '确定');
      await until(tester, () => shown('重试'));
      expect(shown('这台设备已授权'), isFalse);
      await tap(tester, '退出登录');
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await until(tester, () => sender.stage == PairingSenderStage.done);
      await close(tester);
    });

    testWidgets('账号没有密码：引导先设密码', (tester) async {
      server.failure = (_, __) =>
          const PairingApiException(PairingApiException.codePasswordNotSet);
      await show(tester, PairingRequestScreen(receiver: newReceiver()));
      await until(tester, () => shown('设置密码'));
      expect(shown('重新开始'), isFalse);
      await close(tester);
    });
  });

  group('旧设备', () {
    const scanner = Text('CAMERA');

    testWidgets('先警告再开相机；粘贴与扫码同样核对；显示自报名称和短码', (tester) async {
      final receiver = newReceiver();
      addTearDown(receiver.dispose);
      server.deviceName = '\u202e小明的\u0007手机{type}';
      await show(tester,
          PairingAuthorizeScreen(sender: newSender(), scanner: scanner));
      expect(shown('CAMERA'), isFalse);
      expect(
          shown('授权后，这台新设备可以永久读取你的消息，无法远程收回。不要扫描别人发给你的二维码。'),
          isTrue);
      await tap(tester, '我知道了，开始扫码');
      expect(shown('CAMERA'), isTrue);

      clipboard = 'https://example.com';
      await tap(tester, 'DEBUG_PAIR_PASTE');
      expect(shown('这不是授权新设备的二维码'), isTrue);

      unawaited(receiver.start());
      await until(tester, () => receiver.qr != null);
      clipboard = receiver.qr;
      await tap(tester, 'DEBUG_PAIR_PASTE');
      await until(tester, () => shown('对方设备自称：小明的手机{type}（iOS）'));
      expect(server.calls, isNot(contains('payload')), reason: '确认之前不发送');
      await tap(tester, '授权');
      await until(tester, () => shown('在新设备上输入这 6 位数字'));
      expect(find.textContaining(RegExp(r'^\d{6}$')), findsOneWidget);
      unawaited(receiver.submitCode(
          (tester.widget(find.textContaining(RegExp(r'^\d{6}$'))) as Text)
              .data!));
      await until(tester, () => shown('新设备已导入'));
      await close(tester);
    });

    testWidgets('本机不是 ready：不出现警告和相机', (tester) async {
      oldLocal.ready = false;
      await show(tester,
          PairingAuthorizeScreen(sender: newSender(), scanner: scanner));
      expect(shown('本机的密钥状态异常，处理之前不能授权新设备'), isTrue);
      expect(shown('我知道了，开始扫码'), isFalse);
    });
  });

  group('设备列表', () {
    testWidgets('本机、待授权、旧版各自的显示', (tester) async {
      await show(
          tester,
          DeviceListScreen(
              api: _FakeListApi([
            _device('a', current: true),
            _device('b', name: '\u202eB\n机', authorized: false),
            _device('', name: '', legacy: true, authorized: false),
          ])));
      expect(find.text('此设备'), findsOneWidget);
      expect(find.text('B机'), findsOneWidget);
      expect(find.text('待授权'), findsOneWidget, reason: '旧版设备不标待授权');
      expect(find.text('移除'), findsOneWidget, reason: '本机和旧版不能移除');
      expect(find.text('在线'), findsOneWidget);
      expect(find.textContaining('最后活跃：2026-12-22'), findsOneWidget,
          reason: '在线的不显示过时的时间');
      await tester.scrollUntilVisible(find.text('未命名设备'), 200);
      expect(find.text('旧版本，无法单独移除。修改密码可以让全部设备下线'), findsOneWidget);
    });

    testWidgets('重名的带设备号后 4 位，不重名和旧版的不带；下线确认里也带',
        (tester) async {
      await show(
          tester,
          DeviceListScreen(
              api: _FakeListApi([
            _device('00000000000000000000000000001a2b', current: true),
            _device('00000000000000000000000000003c4d', online: true),
            _device('00000000000000000000000000005e6f', name: 'Mac'),
            _device('', legacy: true),
          ])));
      expect(find.text('iPhone #1a2b'), findsOneWidget);
      expect(find.text('iPhone #3c4d'), findsOneWidget);
      expect(find.text('iOS 26.1'), findsNWidgets(3));
      expect(find.text('Mac'), findsOneWidget);
      expect(find.text('在线'), findsNWidgets(2));
      await tester.tap(find.text('移除').first);
      await tester.pumpAndSettle();
      expect(
          find.descendant(
              of: find.byType(CupertinoAlertDialog),
              matching: find.text('iPhone (iOS 26.1) #3c4d')),
          findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('iPhone'), 200);
    });

    testWidgets('只拆 App 自己生成的名字，类型对不上或自己起的名字原样显示', (tester) async {
      await show(
          tester,
          DeviceListScreen(
              api: _FakeListApi([
            _device('a', name: 'Mac (macOS 27.2)'),
            _device('b', name: '小明的 iPhone (旧)'),
          ])));
      expect(find.text('Mac (macOS 27.2)'), findsOneWidget,
          reason: '自称 Mac，登记的却是 iOS');
      expect(find.text('小明的 iPhone (旧)'), findsOneWidget);
    });

    testWidgets('下线要确认；取消不发请求；失败有提示', (tester) async {
      final api = _FakeListApi([_device('a', current: true), _device('b')]);
      await show(tester, DeviceListScreen(api: api));
      await tap(tester, '移除');
      await tester.pumpAndSettle();
      expect(find.textContaining('它已经保存的密钥和聊天记录无法远程清除。'),
          findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(api.removed, isEmpty);

      api.fail = true;
      await tap(tester, '移除');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CupertinoDialogAction, '移除'));
      await tester.pumpAndSettle();
      expect(shown('移除失败，请重试'), isTrue);
      expect(shown('加载设备列表失败，请重试'), isTrue);
      api.fail = false;
      await tap(tester, '重试');
      await tester.pumpAndSettle(const Duration(seconds: 1));

      await tap(tester, '移除');
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CupertinoDialogAction, '移除'));
      await tester.pumpAndSettle();
      expect(api.removed, ['b']);
      expect(find.text('移除'), findsNothing);
      expect(find.text('没有其他设备'), findsOneWidget);
    });

    testWidgets('移除所有其他设备：取消不发请求；不含本机和旧版；失败就停下，可以再来',
        (tester) async {
      final api = _FakeListApi([
        _device('a', current: true),
        _device('b', name: 'B'),
        _device('c', name: 'C', authorized: false),
        _device('d', name: 'D'),
        _device('', name: '旧', legacy: true),
      ]);
      await show(tester, DeviceListScreen(api: api));
      expect(find.textContaining('旧版本的设备不包括在内'), findsOneWidget);
      Future<void> open() async {
        await tap(tester, '移除所有其他设备');
        await tester.pumpAndSettle();
      }

      await open();
      expect(find.textContaining('3 台设备需要重新登录'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(api.removed, isEmpty);

      api.failAt = 'c';
      await open();
      await tester.tap(find.widgetWithText(CupertinoDialogAction, '移除'));
      await tester.pumpAndSettle();
      expect(api.removed, ['b'], reason: 'c 失败后不再往下');
      expect(shown('有设备没能移除，请重试'), isTrue);

      api.failAt = null;
      await tester.pumpAndSettle(const Duration(seconds: 5));
      await open();
      await tester.tap(find.widgetWithText(CupertinoDialogAction, '移除'));
      await tester.pumpAndSettle();
      expect(api.removed, ['b', 'c', 'd']);
      expect(find.text('移除所有其他设备'), findsNothing,
          reason: '只剩本机和旧版，没有可以移除的');
    });

    testWidgets('只有旧版、或分不清本机时，不显示移除所有', (tester) async {
      for (final devices in [
        [_device('a', current: true), _device('', legacy: true)],
        [_device('a'), _device('b')],
        [_device('a', current: true)],
      ]) {
        await show(tester, DeviceListScreen(api: _FakeListApi(devices)));
        expect(find.text('移除所有其他设备'), findsNothing);
        expect(find.text('其他设备'), findsOneWidget);
      }
    });
  });

  for (final (name, theme) in [
    ('经典蓝', AppSkin.classicBlueTheme()),
    ('声呐', AppSkin.sonarDarkTheme()),
  ]) {
    testWidgets('$name：三种语言都完整显示，没有溢出', (tester) async {
      for (final lang in AppLanguage.values) {
        await tester.runAsync(() => settings.put('app_language', lang.code));
        final t = AppText(lang).t;
        await show(tester, PairingRequestScreen(receiver: newReceiver()),
            theme: theme);
        await until(tester, () => shown(t('md_pair_qr_hint')));
        await show(
            tester,
            PairingAuthorizeScreen(
                sender: newSender(), scanner: const SizedBox()),
            theme: theme);
        expect(shown(t('md_auth_warning_body')), isTrue);
        await show(
            tester,
            DeviceListScreen(
                api: _FakeListApi([
              _device('b', authorized: false, name: 'M' * 100),
              _device('', legacy: true),
            ])),
            theme: theme);
        expect(shown(t('md_list_pending')), isTrue);
        await show(tester, const ResetIdentityScreen(), theme: theme);
        expect(shown(t('md_reset_owned_groups')), isTrue);
        expect(tester.takeException(), isNull);
      }
      await close(tester);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(seconds: 10));
      }
    });
  }

  test('Android 机型：启动时读一次；读不到、超时就用原名', () async {
    DeviceIdentity.debugDeviceType = 'android';
    addTearDown(() => DeviceIdentity.debugDeviceType = null);
    await DeviceIdentity.loadDeviceModel(read: () => throw const OSError());
    expect(DeviceIdentity.deviceName, 'Android');
    await DeviceIdentity.loadDeviceModel(
        read: () => Completer<String>().future);
    expect(DeviceIdentity.deviceName, 'Android');
    await DeviceIdentity.loadDeviceModel(read: () async => 'Pixel 9\n');
    expect(DeviceIdentity.deviceName, 'Android (Pixel 9)');
    await DeviceIdentity.loadDeviceModel(read: () async => '');
  });

  test('下线确认不会被看成下线本机；日文统一叫端末', () {
    for (final key in ['md_remove_title', 'md_remove_body']) {
      expect(const AppText(AppLanguage.en).t(key).toLowerCase(),
          isNot(contains('this device')));
      expect(const AppText(AppLanguage.ja).t(key), isNot(contains('この端末')));
    }
    expect(const AppText(AppLanguage.ja).t('md_list_title'), 'ログイン中の端末');
  });

  test('上报的设备名：带系统版本或机型，读不到就只有平台名', () {
    const describe = DeviceIdentity.describeDevice;
    expect(describe('ios', 'Version 26.1 (Build 23B85)'), 'iPhone (iOS 26.1)');
    expect(describe('ios'), 'iPhone');
    expect(describe('macos', 'Version 27.2 (Build 1)'), 'Mac (macOS 27.2)');
    expect(describe('android', 'Pixel 9\n'), 'Android (Pixel 9)');
    expect(describe('android'), 'Android');
    expect(describe('windows', '"Windows 11" 10.0'), 'Windows');
  });
}
