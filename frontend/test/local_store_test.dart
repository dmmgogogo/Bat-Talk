// 本地数据加密入口（docs/desktop-and-distribution-plan.md 3.1、3.2）。
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/chat_local_state.dart';
import 'package:bat_talk/services/key_service.dart';
import 'package:bat_talk/services/local_store.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_id_ledger.dart';
import 'package:bat_talk/services/patch_update_service.dart';
import 'package:bat_talk/services/sync/sync_state_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

const _token = 'KNOWN-TOKEN-0123456789';
final _privateKey = base64Encode(List.generate(32, (i) => i + 1));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const keychain = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  const keyName = 'hive_master_key_v1';

  late Directory root;
  late Directory dir;
  late Directory cache;
  final items = <String, String>{};
  final calls = <MethodCall>[];

  /// 返回非 null 时替代默认的钥匙串行为。
  Future<Object?> Function(MethodCall)? override;

  Future<void> restart() async {
    await Hive.close();
    LocalStore.debugReset();
  }

  Map<String, List<int>> snapshot() => {
        for (final f in dir.listSync().whereType<File>())
          f.uri.pathSegments.last: f.readAsBytesSync()
      };

  Iterable<MethodCall> writes() => calls.where((c) => c.method == 'write');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('local_store');
    dir = Directory('${root.path}/Documents')..createSync();
    cache = Directory('${root.path}/Library/Caches')
      ..createSync(recursive: true);
    Hive.init(dir.path);
    items.clear();
    calls.clear();
    override = null;
    messenger.setMockMethodCallHandler(pathProvider, (_) async => cache.path);
    messenger.setMockMethodCallHandler(keychain, (call) async {
      calls.add(call);
      if (override != null) return override!(call);
      final key = call.arguments['key'] as String;
      if (call.method == 'write') {
        items[key] = call.arguments['value'] as String;
        return null;
      }
      return items[key];
    });
    DesktopLayout.debugOverride = true;
    LocalStore.debugUseKeychain = true;
  });
  tearDown(() async {
    await restart();
    DesktopLayout.debugOverride = null;
    LocalStore.debugUseKeychain = false;
    await root.delete(recursive: true);
  });

  /// 首次启动并写入数据，再退出。
  Future<void> seed() async {
    await LocalStore.init();
    final user = await LocalStore.openBox(AppConfig.userBox);
    await user.put('token', _token);
    final keys = await LocalStore.openBox(AppConfig.keysBox);
    await keys.put('local_keypair', jsonEncode({'privateKey': _privateKey}));
    await restart();
    calls.clear();
  }

  /// 启动必须失败，而且不碰磁盘、不写钥匙串。返回失败原因。
  Future<String> expectRefused() async {
    final before = snapshot();
    Object? error;
    try {
      await LocalStore.init();
    } catch (e) {
      error = e;
    }
    expect(error, isA<LocalStoreUnavailable>());
    expect(snapshot(), before);
    expect(writes(), isEmpty);
    expect(LocalStore.cipher, isNull);
    await expectLater(LocalStore.openBox(AppConfig.keysBox),
        throwsA(isA<LocalStoreUnavailable>()));
    expect(snapshot(), before, reason: '取不到主钥时打开 box 不能碰文件');
    return '$error';
  }

  group('桌面', () {
    test('首次启动生成主钥；重启后能读出；文件里没有明文 token 和私钥', () async {
      await seed();
      expect(base64Decode(items[keyName]!), hasLength(32));
      for (final MapEntry(key: name, value: bytes) in snapshot().entries) {
        final text = latin1.decode(bytes);
        for (final secret in [_token, _privateKey, items[keyName]!]) {
          expect(text, isNot(contains(secret)), reason: name);
        }
      }
      await LocalStore.init();
      expect(writes(), isEmpty);
      expect((await LocalStore.openBox(AppConfig.userBox)).get('token'), _token);
      expect(calls, hasLength(1), reason: '启动时只读一次');
      expect(calls.single.arguments['options']['useDataProtectionKeyChain'],
          'false');
    });

    test('调试版的主钥存文件，不碰钥匙串，重启后能读出', () async {
      LocalStore.debugUseKeychain = false;
      await seed();
      expect(calls, isEmpty);
      expect(File('${dir.path}/debug_master_key').readAsStringSync(),
          startsWith('DEBUG_MASTER_KEY_FILE:'));
      await LocalStore.init();
      expect((await LocalStore.openBox(AppConfig.userBox)).get('token'), _token);
    });

    test('没有主钥但已有数据：报错，不生成新钥，不动文件', () async {
      await seed();
      items.clear();
      await expectRefused();
      // 压缩到一半退出时只有 .hivec
      for (final name in ['user', 'keys']) {
        File('${dir.path}/$name.hive').renameSync('${dir.path}/$name.hivec');
      }
      await expectRefused();
    });

    test('升级前的明文数据没有主钥：报错，不截断', () async {
      final old = await Hive.openBox(AppConfig.userBox);
      await old.put('token', _token);
      await old.close();
      await expectRefused();
    });

    test('钥匙串的任何错误都不当成没有：有没有数据都不生成新钥', () async {
      final failures = <Future<Object?> Function(MethodCall)>[
        for (final status in [-25308, -25315, -25293, -128, -34018])
          (_) async => throw PlatformException(
              code: 'KEYCHAIN_UNAVAILABLE',
              message: 'SECRET-MESSAGE',
              details: status),
        (_) async => throw StateError('SECRET-MESSAGE'),
        (_) async => 42, // 类型不对
      ];
      for (final seeded in [false, true]) {
        if (seeded) {
          override = null;
          await seed();
        }
        for (final failure in failures) {
          override = failure;
          expect(await expectRefused(), isNot(contains('SECRET-MESSAGE')));
        }
      }
      override = null;
      await LocalStore.init();
      expect((await LocalStore.openBox(AppConfig.userBox)).get('token'), _token,
          reason: '恢复后重试能读出');
    });

    test('写入失败、读回不一致：报错，不启用', () async {
      override = (c) async => c.method == 'write'
          ? throw PlatformException(code: 'KEYCHAIN_UNAVAILABLE')
          : null;
      await expectLater(
          LocalStore.init(), throwsA(isA<LocalStoreUnavailable>()));
      override = (c) async => null; // 写入报成功，其实没存下
      await expectLater(
          LocalStore.init(), throwsA(isA<LocalStoreUnavailable>()));
      expect(LocalStore.cipher, isNull);
      expect(dir.listSync(), isEmpty);
    });

    test('主钥格式不对或不是这份数据的：报错，不动文件，原因里没有主钥', () async {
      await seed();
      final good = items[keyName]!;
      for (final bad in [
        '',
        'NOT*BASE64',
        base64Encode(List.filled(31, 7)),
        base64Encode(List.filled(32, 7)),
      ]) {
        items[keyName] = bad;
        final reason = await expectRefused();
        if (bad.isNotEmpty) expect(reason, isNot(contains(bad)));
      }
      items[keyName] = good;
      final check = File('${dir.path}/master_key.check');
      final saved = check.readAsStringSync();
      check.deleteSync();
      await expectRefused();
      check.writeAsStringSync(saved);
      await LocalStore.init();
      expect((await LocalStore.openBox(AppConfig.userBox)).get('token'), _token);
    });

    test('清除 settings 以外的全部：旧 box 不能再写，常用的马上能用，主钥保留', () async {
      await LocalStore.init();
      final boxes = {
        for (final name in [
          AppConfig.userBox,
          AppConfig.settingsBox,
          AppConfig.keysBox,
          AppConfig.sessionsBox,
          'chat_msg_prod_u1_5',
          'mids_prod_u1_',
        ])
          name: await LocalStore.openBox(name)
      };
      for (final box in boxes.values) {
        await box.put('k', 'v');
      }
      File('${dir.path}/sync_state.hive').writeAsStringSync('没有打开的');
      File('${dir.path}/keys.hivec').writeAsStringSync('压缩剩下的');
      final image = File('${cache.path}/encrypted_images/a.dec')
        ..createSync(recursive: true);
      final key = items[keyName];

      await LocalStore.wipeAllExceptSettings();

      expect(image.existsSync(), isFalse);
      final left = snapshot()
        ..removeWhere((name, bytes) => bytes.isEmpty);
      expect(left.keys.toSet(), {'settings.hive', 'master_key.check'});
      expect(
          dir.listSync().map((f) => f.uri.pathSegments.last).toSet().difference(
              {for (final n in ['user', 'keys', 'sessions', 'settings']) ...['$n.hive', '$n.lock']}),
          {'master_key.check'});
      expect(items[keyName], key);
      expect(Hive.box(AppConfig.settingsBox).get('k'), 'v');
      for (final name in ['user', 'keys', 'sessions']) {
        expect(Hive.box(name).isEmpty, isTrue);
      }
      await expectLater(
          () => boxes['keys']!.put('k', 'v'), throwsA(isA<HiveError>()));
      // 之后照常写入，重启能读出
      await Hive.box(AppConfig.keysBox).put('k', 'new');
      await restart();
      await LocalStore.init();
      expect((await LocalStore.openBox(AppConfig.keysBox)).get('k'), 'new');
    });

    test('清除时有删不掉的：报错，其余的照删，常用的仍能用', () async {
      await LocalStore.init();
      for (final name in ['user', 'keys', 'sessions', 'settings']) {
        await (await LocalStore.openBox(name)).put('k', 'v');
      }
      final stuck = File('${dir.path}/stuck.hive')..writeAsStringSync('x');
      Process.runSync('chflags', ['uchg', stuck.path]);
      addTearDown(() => Process.runSync('chflags', ['nouchg', stuck.path]));
      await expectLater(LocalStore.wipeAllExceptSettings(),
          throwsA(isA<FileSystemException>()));
      expect(Hive.box(AppConfig.keysBox).isEmpty, isTrue);
      expect(Hive.box(AppConfig.settingsBox).get('k'), 'v');
      Process.runSync('chflags', ['nouchg', stuck.path]);
      await LocalStore.wipeAllExceptSettings();
      expect(stuck.existsSync(), isFalse);
    });

    test('错误页的清除：连 settings 一起删，之后能重新启动', () async {
      await seed();
      items.clear();
      await expectRefused();
      await LocalStore.wipeAll();
      expect(dir.listSync().where((f) => f.path.contains('.hive')), isEmpty);
      await LocalStore.init();
      expect(items[keyName], isNotNull);
      expect((await LocalStore.openBox(AppConfig.userBox)).isEmpty, isTrue);
    });
  });

  group('手机', () {
    setUp(() => DesktopLayout.debugOverride = null);

    test('升级前的数据经各个服务照常读出，不碰钥匙串，不多出文件', () async {
      const account = 'prod_u1_';
      final old = <String, Map<String, Object>>{
        AppConfig.userBox: {'token': _token},
        AppConfig.keysBox: {
          'u1_identity_key_pair': _privateKey,
          'u1_registration_id': 7,
          'u1_device_id': 'd',
        },
        AppConfig.settingsBox: {'install_device_id': 'x'},
        AppConfig.sessionsBox: {'s': 1},
        'chat_msg_${account}5': {
          'messages': [
            {'id': 1, 'text': '旧消息'}
          ]
        },
        'mids_$account': {'c|2|m': 9},
        'sync_state': {'${account}ev': 3, '${account}ev_init': true},
        'chat_local_state': {
          '${account}pinned_msg_conv_5': {'text': '置顶'},
          'prompted_patch_number': 4,
        },
      };
      for (final MapEntry(key: name, value: data) in old.entries) {
        await (await Hive.openBox(name)).putAll(data);
      }
      await Hive.close();
      final before = snapshot();

      await LocalStore.init();
      expect(LocalStore.cipher, isNull);
      for (final MapEntry(key: name, value: data) in old.entries) {
        expect((await LocalStore.openBox(name)).toMap(), data, reason: name);
      }
      expect((await KeyService().getLocalKeys(userId: 1))!['identity_key_pair'],
          _privateKey);
      expect(await MessageCacheService(account: account).getChatMessages(5),
          hasLength(1));
      expect(
          await const MessageIdLedger()
              .claim(account, 'c', 2, 'm', id: 10, messageKey: 'k'),
          isFalse);
      expect(
          (await HiveSyncState.open((prefix: account, userId: 1)))
              .cursorOf('ev'),
          3);
      final local = ChatLocalState(account: account);
      expect((await local.open()).get(local.pinnedMessage('conv_5')),
          {'text': '置顶'});
      expect(await HivePromptedPatchStore().load(), 4);
      await Hive.close();
      expect(snapshot(), before);
      expect(calls, isEmpty);
    });

    test('写出的文件和直接用 Hive 一字节不差', () async {
      Future<List<int>> write(
          String path, Future<Box> Function(String) open) async {
        Directory(path).createSync();
        Hive.init(path);
        final box = await open('keys');
        await box.put('k', {'text': '内容', 'n': 1});
        await box.delete('k');
        await box.put('j', [1, 'x']);
        await Hive.close();
        return File('$path/keys.hive').readAsBytesSync();
      }

      expect(await write('${root.path}/a', LocalStore.openBox),
          await write('${root.path}/b', Hive.openBox));
    });
  });

  test('lib 里只有 local_store.dart 直接打开 box', () {
    final naked = RegExp(r'Hive\s*\.\s*open(Lazy)?Box\b');
    final found = [
      for (final f in Directory('lib').listSync(recursive: true))
        if (f is File &&
            f.path.endsWith('.dart') &&
            naked.hasMatch(f.readAsStringSync()))
          f.path
    ];
    expect(found, ['lib/services/local_store.dart']);
  });
}
