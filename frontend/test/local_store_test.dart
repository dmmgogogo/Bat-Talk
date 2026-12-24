// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 本地数据加密入口。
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
      if (call.method == 'resetPromptGuard') return null;
      final key = call.arguments['key'] as String;
      if (call.method == 'delete') return items.remove(key);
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
  /// [keyLost] 决定错误页给不给「清除」。
  Future<String> expectRefused({bool keyLost = false}) async {
    final before = snapshot();
    Object? error;
    try {
      await LocalStore.init();
    } catch (e) {
      error = e;
    }
    expect(error, isA<LocalStoreUnavailable>());
    expect((error as LocalStoreUnavailable).keyLost, keyLost);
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
      expect(calls.single.arguments['options'], {
        ...calls.single.arguments['options'] as Map,
        'useDataProtectionKeyChain': 'false',
        'accountName': 'com.battalk.app.mac',
      });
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
      await expectRefused(keyLost: true);
      // 压缩到一半退出时只有 .hivec
      for (final name in ['user', 'keys']) {
        File('${dir.path}/$name.hive').renameSync('${dir.path}/$name.hivec');
      }
      await expectRefused(keyLost: true);
    });

    test('升级前的明文数据没有主钥：报错，不截断', () async {
      final old = await Hive.openBox(AppConfig.userBox);
      await old.put('token', _token);
      await old.close();
      await expectRefused(keyLost: true);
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
        final reason = await expectRefused(keyLost: true);
        if (bad.isNotEmpty) expect(reason, isNot(contains(bad)));
      }
      items[keyName] = good;
      await LocalStore.init();
      expect((await LocalStore.openBox(AppConfig.userBox)).get('token'), _token);
    });

    test('校验文件丢了或坏了：用数据确认主钥，补写后正常启动，不改 box 文件', () async {
      await seed();
      final check = File('${dir.path}/master_key.check');
      final saved = check.readAsStringSync();
      final before = snapshot();
      for (final damage in [check.deleteSync, () => check.writeAsStringSync('x')]) {
        damage();
        await LocalStore.init();
        expect(check.readAsStringSync(), saved);
        expect(snapshot(), before, reason: '试解不能改动文件');
        expect((await LocalStore.openBox(AppConfig.userBox)).get('token'), _token);
        await restart();
      }
      // 只有压缩剩下的文件、另有写坏的缓存，也认得出来
      check.deleteSync();
      File('${dir.path}/keys.hive').renameSync('${dir.path}/keys.hivec');
      File('${dir.path}/chat_msg_prod_u1_5.hive').writeAsStringSync('写坏的缓存内容');
      await LocalStore.init();
      expect((await LocalStore.openBox(AppConfig.keysBox)).isNotEmpty, isTrue);
      await restart();

      // 只有缓存、没有一个解得开，也不能当成对得上
      check.deleteSync();
      final stash = Directory('${root.path}/stash')..createSync();
      for (final name in ['user', 'keys']) {
        File('${dir.path}/$name.hive').renameSync('${stash.path}/$name.hive');
      }
      await expectRefused(keyLost: true);
      for (final name in ['user', 'keys']) {
        File('${stash.path}/$name.hive').renameSync('${dir.path}/$name.hive');
      }
      await LocalStore.init();
      await restart();

      // 启动要打开的 box 有一个解不开就不能往下走，打开会把它截断
      check.deleteSync();
      File('${dir.path}/keys.hive').writeAsBytesSync(List.filled(64, 9));
      expect(await expectRefused(keyLost: true), contains('不匹配'));
    });

    test('只清除一个账号：同号段的其他账号、设置都保留，旧 box 不能再写', () async {
      await LocalStore.init();
      const mine = 'prod_u4_', others = ['prod_u42_', 'dev_u4_', 'prod_u14_'];
      final shared = {
        for (final name in ['keys', 'sessions', 'sync_state', 'chat_local_state', 'settings'])
          name: await LocalStore.openBox(name)
      };
      for (final account in [mine, ...others]) {
        for (final name in ['keys', 'sessions', 'sync_state', 'chat_local_state']) {
          await shared[name]!.put('${account}k', '$name$account');
        }
        await shared['chat_local_state']!
            .put(ChatLocalState(account: account).archivedGroups, [7]);
        for (final name in ['chat_msg_${account}5', 'group_msg_${account}7', 'mids_$account']) {
          await (await LocalStore.openBox(name)).put('k', 'v');
        }
      }
      final local = shared['chat_local_state']!;
      await shared['keys']!.put('u4_identity_key_pair', 'x');
      await shared['keys']!.put('u42_identity_key_pair', 'x');
      for (final id in ['4', '42']) {
        await local.putAll({
          'pinned_groups_$id': [1],
          'muted_groups_$id': [1],
          'expression_panel_tab_$id': 1,
          'sticker_recent_$id': ['a'],
          'group_cleared_before_${id}_7': 3,
        });
      }
      await shared['settings']!.put('k', 'v');
      final key = items[keyName];
      Directory('${dir.path}/quarantine').createSync();

      await LocalStore.wipeAccount(mine);

      for (final MapEntry(key: name, value: bytes) in snapshot().entries) {
        expect(name, isNot(contains(mine)));
        expect(latin1.decode(bytes), isNot(contains(mine)), reason: name);
      }
      expect(Directory('${dir.path}/quarantine').existsSync(), isFalse);
      final keys = Hive.box(AppConfig.keysBox);
      expect(keys.keys.toSet(),
          {for (final a in others) '${a}k', 'u42_identity_key_pair'});
      expect(keys.get('prod_u42_k'), 'keysprod_u42_');
      expect(Hive.box(AppConfig.sessionsBox).length, others.length);
      final left = await LocalStore.openBox('chat_local_state');
      expect(left.keys.toSet(), {
        for (final a in others) ...['${a}k', '${a}archived_groups'],
        'pinned_groups_42',
        'muted_groups_42',
        'expression_panel_tab_42',
        'sticker_recent_42',
        'group_cleared_before_42_7',
      });
      for (final a in others) {
        expect((await LocalStore.openBox('chat_msg_${a}5')).get('k'), 'v');
        expect((await LocalStore.openBox('mids_$a')).get('k'), 'v');
      }
      expect(Hive.box(AppConfig.settingsBox).get('k'), 'v');
      expect(items[keyName], key);
      await expectLater(
          () => shared['keys']!.put('${mine}k', 'v'), throwsA(isA<HiveError>()));
      await expectLater(LocalStore.wipeAccount('prod_u4'), throwsArgumentError);
      await restart();
      await LocalStore.init();
      expect((await LocalStore.openBox(AppConfig.keysBox)).get('dev_u4_k'),
          'keysdev_u4_');
    });

    test('清除账号时有删不掉的：报错，其余的照删，再清一次成功', () async {
      await LocalStore.init();
      await (await LocalStore.openBox(AppConfig.keysBox)).put('prod_u4_k', 'v');
      final stuck = File('${dir.path}/chat_msg_prod_u4_1.hive')
        ..writeAsStringSync('x');
      Process.runSync('chflags', ['uchg', stuck.path]);
      addTearDown(() => Process.runSync('chflags', ['nouchg', stuck.path]));
      await expectLater(LocalStore.wipeAccount('prod_u4_'),
          throwsA(isA<FileSystemException>()));
      expect(Hive.box(AppConfig.keysBox).isEmpty, isTrue);
      Process.runSync('chflags', ['nouchg', stuck.path]);
      await LocalStore.wipeAccount('prod_u4_');
      expect(stuck.existsSync(), isFalse);
    });

    Map<String, List<int>> quarantined() => {
          for (final f
              in Directory('${dir.path}/quarantine').listSync().whereType<File>())
            f.uri.pathSegments.last: f.readAsBytesSync()
        };

    test('钥匙串读写不了时点清除：什么都不删，恢复后数据还在', () async {
      await seed();
      final before = snapshot();
      for (final broken in <Future<Object?> Function(MethodCall)>[
        (_) async => throw PlatformException(
            code: 'KEYCHAIN_UNAVAILABLE', details: -25308),
        (c) async => c.method == 'read' ? 'other' : null, // 写了但读回不对
      ]) {
        override = broken;
        await expectLater(
            LocalStore.wipeAll(), throwsA(isA<LocalStoreUnavailable>()));
        expect(snapshot(), before);
      }
      override = null;
      await LocalStore.retry();
      expect((await LocalStore.openBox(AppConfig.userBox)).get('token'), _token);
      expect(items.keys, [keyName], reason: '试写的条目不留下');
    });

    test('错误页的清除：旧文件移到一边，能重新启动；原主钥找回来还能人工恢复', () async {
      await seed();
      final old = items.remove(keyName)!;
      await expectRefused(keyLost: true);
      final before = snapshot();
      await LocalStore.wipeAll();
      expect(snapshot(), isEmpty);
      expect(quarantined(), before);
      await LocalStore.init();
      expect((await LocalStore.openBox(AppConfig.userBox)).isEmpty, isTrue);
      await restart();

      final newKey = items[keyName]!;
      Hive.init('${dir.path}/quarantine');
      items[keyName] = old;
      await LocalStore.init();
      expect((await LocalStore.openBox(AppConfig.userBox)).get('token'), _token);
      await restart();
      Hive.init(dir.path);

      // 再来一次只留最近一份；没有数据时不能用空的顶掉它
      items[keyName] = newKey;
      await LocalStore.init();
      await (await LocalStore.openBox('second')).put('k', 'v');
      await restart();
      items.clear();
      await LocalStore.wipeAll();
      expect(quarantined().keys, contains('second.hive'));
      await LocalStore.wipeAll();
      expect(quarantined().keys, contains('second.hive'));
      expect(dir.listSync().whereType<Directory>(), hasLength(1));
    });

    test('移到一半退出：再清一次接着移，前一半不丢', () async {
      await seed();
      final before = snapshot();
      items.clear();
      Directory('${dir.path}/quarantine.partial').createSync();
      File('${dir.path}/keys.hive')
          .renameSync('${dir.path}/quarantine.partial/keys.hive');
      await expectRefused(keyLost: true);
      await LocalStore.wipeAll();
      expect(quarantined(), before);
    });

    test('用户点重试才让守卫复位，启动时不复位', () async {
      await seed();
      var latched = true;
      override = (c) async {
        if (c.method == 'resetPromptGuard') {
          latched = false;
          return null;
        }
        if (latched) {
          throw PlatformException(code: 'KEYCHAIN_UNAVAILABLE', details: -25308);
        }
        return items[c.arguments['key']];
      };
      await expectRefused();
      await expectRefused();
      await LocalStore.retry();
      expect((await LocalStore.openBox(AppConfig.userBox)).get('token'), _token);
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
