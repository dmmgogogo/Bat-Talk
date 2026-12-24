// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kDebugMode, visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hive/hive.dart';
// Hive 没有公开自己的目录。升级 hive 后这里若不再适用会直接编译失败
// ignore: implementation_imports
import 'package:hive/src/binary/binary_reader_impl.dart' show BinaryReaderImpl;
// ignore: implementation_imports
import 'package:hive/src/hive_impl.dart' show HiveImpl;

import '../config/app_config.dart';
import '../platform/desktop_caps.dart';
import 'local_content_cleaner.dart';
import 'message_cache_service.dart';

/// 取不到本地数据的主钥。[reason] 只进日志，不含密钥内容，不直接显示给用户。
class LocalStoreUnavailable implements Exception {
  const LocalStoreUnavailable(this.reason, {this.keyLost = false});

  final String reason;

  /// 确定现有数据已经打不开：钥匙串读取成功但没有主钥，或主钥确实不是这份数据的。
  /// 只有这时才能让用户清除；读取出错（锁定、拒绝访问等）时主钥多半还在。
  final bool keyLost;

  @override
  String toString() => 'LocalStoreUnavailable: $reason';
}

/// 打开 Hive box 的唯一入口（方案 3.1）。
///
/// 手机：不加密，等同直接调用 Hive，磁盘格式不变。
/// 桌面：用钥匙串里的主钥加密全部 box。
///
/// Hive 用错误的钥（或用钥打开明文 box）时不会报错，而是当成文件损坏把
/// 内容截断。所以主钥缺失或与现有数据不匹配时，必须在打开任何 box 之前就抛错。
class LocalStore {
  LocalStore._();

  /// 测试里替换 [init] 的行为，用完还原成 null。
  @visibleForTesting
  static Future<void> Function()? debugInit;

  /// 测试是调试构建，设为 true 才走钥匙串，用完还原。
  @visibleForTesting
  static bool debugUseKeychain = false;

  /// 模拟重新启动：忘掉内存里的主钥。
  @visibleForTesting
  static void debugReset() => _cipher = null;

  static const String _keyName = 'hive_master_key_v1';

  /// 主钥的校验值，和 box 放在一起。主钥是 32 字节随机数，从校验值推不出来。
  static const String _checkFile = 'master_key.check';

  static const FlutterSecureStorage _keychain = FlutterSecureStorage(
    // 插件默认用数据保护钥匙串，那要额外的签名权限（方案 3.2）。
    // 默认的 service 是所有用这个插件的应用共用的，换成自己的包名
    mOptions: MacOsOptions(
        accountName: 'com.battalk.app.mac', useDataProtectionKeyChain: false),
  );
  static const Duration _keychainTimeout = Duration(seconds: 10);

  static HiveCipher? _cipher;

  /// 用户点「重试」时调用：被钥匙串拒绝过一次之后原生守卫不再访问，先让它复位。
  /// 只能由用户的操作触发，不能用来自动重试。
  static Future<void> retry() async {
    if (DesktopCaps.isDesktop && !(kDebugMode && !debugUseKeychain)) {
      try {
        await const MethodChannel('plugins.it_nomads.com/flutter_secure_storage')
            .invokeMethod<void>('resetPromptGuard')
            .timeout(_keychainTimeout);
      } catch (_) {
        // 复位不了就照旧读取，仍被拒绝时照常报错
      }
    }
    await init();
  }

  /// 在 Hive.initFlutter() 之后、打开任何 box 之前调用；失败后用 [retry]。
  /// 手机：什么都不做。桌面：从钥匙串取主钥，没有且本机没有任何 box 文件时生成并写入。
  /// 失败一律抛 [LocalStoreUnavailable]，不返回空钥、不退回明文。
  static Future<void> init() async {
    final override = debugInit;
    if (override != null) return override();
    if (!DesktopCaps.isDesktop || _cipher != null) return;
    try {
      _cipher = HiveAesCipher(await _loadKey());
    } catch (e) {
      throw _unavailable(e);
    }
  }

  static LocalStoreUnavailable _unavailable(Object e) {
    if (e is LocalStoreUnavailable) return e;
    if (e is PlatformException) {
      // message 和 details 由原生给出，只取其中的状态码
      final status = e.details;
      return LocalStoreUnavailable(
          '钥匙串出错 ${e.code} ${status is int ? status : ''}');
    }
    // 异常的内容可能带着密钥，只留类型
    return LocalStoreUnavailable('取主钥失败 ${e.runtimeType}');
  }

  static Future<List<int>> _loadKey() async {
    final dir = _directory;
    final hasData = (await _boxNames(dir)).isNotEmpty;
    final stored = await _readKey(dir);
    var key = _decodeKey(stored);
    if (key == null) {
      if (hasData) {
        throw LocalStoreUnavailable(
            stored == null ? '没有主钥，但本机已有数据' : '主钥格式不对，但本机已有数据',
            keyLost: true);
      }
      key = Hive.generateSecureKey();
      final encoded = base64Encode(key);
      await _writeKey(dir, encoded);
      if (await _readKey(dir) != encoded) {
        throw const LocalStoreUnavailable('主钥写入后读回的不一致');
      }
    }
    final check = File('${dir.path}/$_checkFile');
    final expected = _checkValue(key);
    final saved = await check.exists() ? await check.readAsString() : null;
    if (saved == expected) return key;
    // 校验文件丢了或坏了不代表主钥不对，直接用数据确认
    if (hasData && !await _opensData(dir, HiveAesCipher(key))) {
      throw const LocalStoreUnavailable('主钥与本机数据不匹配', keyLost: true);
    }
    await _replaceFile(check, expected);
    return key;
  }

  /// [cipher] 能不能解开现有的 box。只读每个文件的第一条记录，不经过会截断文件的 Hive.openBox。
  ///
  /// 启动时要打开的几个必须都能解开，其他的有一个能解开就行：个别缓存写坏了不影响判断。
  static Future<bool> _opensData(Directory dir, HiveCipher cipher) async {
    const required = {
      AppConfig.keysBox,
      AppConfig.userBox,
      AppConfig.settingsBox,
      AppConfig.sessionsBox,
    };
    var opened = false;
    var hasContent = false;
    for (final name in await _boxNames(dir)) {
      var file = File('${dir.path}/$name.hive');
      if (!await file.exists()) file = File('${dir.path}/$name.hivec');
      if (await file.length() == 0) continue;
      hasContent = true;
      if (await _opensFirstFrame(file, cipher)) {
        opened = true;
      } else if (required.contains(name)) {
        return false;
      }
    }
    return opened || !hasContent;
  }

  static Future<bool> _opensFirstFrame(File file, HiveCipher cipher) async {
    final raf = await file.open();
    try {
      final head = await raf.read(4);
      if (head.length < 4) return false;
      final length = ByteData.sublistView(head).getUint32(0, Endian.little);
      if (length < 8 || length > await raf.length()) return false;
      await raf.setPosition(0);
      final frame = await raf.read(length);
      try {
        // 校验和里混入了主钥，不对时返回 null
        return BinaryReaderImpl(frame, Hive as HiveImpl)
                .readFrame(cipher: cipher) !=
            null;
      } catch (_) {
        return false;
      }
    } finally {
      await raf.close();
    }
  }

  static List<int>? _decodeKey(String? encoded) {
    if (encoded == null) return null;
    try {
      final key = base64Decode(encoded);
      return key.length == 32 ? key : null;
    } on FormatException {
      return null;
    }
  }

  static String _checkValue(List<int> key) =>
      sha256.convert([...utf8.encode('bat_talk/$_keyName/check'), ...key]).toString();

  /// 没有这一项时返回 null，读取出错一律抛异常。
  static Future<String?> _readKey(Directory dir) async {
    if (kDebugMode && !debugUseKeychain) return _readDebugKey(dir);
    return _keychain.read(key: _keyName).timeout(_keychainTimeout);
  }

  static Future<void> _writeKey(Directory dir, String encoded) async {
    if (kDebugMode && !debugUseKeychain) return _writeDebugKey(dir, encoded);
    return _keychain
        .write(key: _keyName, value: encoded)
        .timeout(_keychainTimeout);
  }

  // 调试版是临时签名，每次重编都变，传统钥匙串不认，主钥改存容器里的文件。
  // kDebugMode 是编译期常量，发布版里没有下面两个函数；发版脚本按标记串核对。
  static const String _debugKeyFile = 'debug_master_key';

  static Future<String?> _readDebugKey(Directory dir) async {
    final file = File('${dir.path}/$_debugKeyFile');
    if (!await file.exists()) return null;
    return (await file.readAsString()).replaceFirst('DEBUG_MASTER_KEY_FILE:', '');
  }

  static Future<void> _writeDebugKey(Directory dir, String encoded) =>
      _replaceFile(File('${dir.path}/$_debugKeyFile'),
          'DEBUG_MASTER_KEY_FILE:$encoded');

  /// 先写临时文件再改名，中途退出不会留下写了一半的内容。
  static Future<void> _replaceFile(File file, String content) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(content, flush: true);
    await temp.rename(file.path);
  }

  static Directory get _directory {
    // ignore: invalid_use_of_visible_for_testing_member
    final path = (Hive as HiveImpl).homePath;
    if (path == null) throw const LocalStoreUnavailable('Hive 还没有初始化');
    return Directory(path);
  }

  static final RegExp _boxFile = RegExp(r'^(.+)\.(hive|hivec|lock)$');

  /// 磁盘上的 box。只剩 `.lock` 的没有数据，[withLocks] 为 true 时才算。
  static Future<Set<String>> _boxNames(Directory dir,
      {bool withLocks = false}) async {
    if (!await dir.exists()) return {};
    return {
      await for (final entity in dir.list(followLinks: false))
        if (_boxFile.firstMatch(entity.uri.pathSegments.last) case final match?)
          if (withLocks || match.group(2) != 'lock') match.group(1)!
    };
  }

  /// 手机恒为 null。
  static HiveCipher? get cipher => DesktopCaps.isDesktop ? _cipher : null;

  /// 等同 Hive.openBox，带上 [cipher]。
  static Future<Box<T>> openBox<T>(String name) async {
    if (DesktopCaps.isDesktop && _cipher == null) {
      // 按明文打开会截断已加密的文件，或把内容明文落盘
      throw const LocalStoreUnavailable('还没有取得主钥，不能打开 box');
    }
    return Hive.openBox<T>(name, encryptionCipher: cipher);
  }

  /// 桌面主动登出、被其他设备移除时调用（方案 3.3）：真删 [account]（账号前缀，如
  /// `prod_u1_`）的密钥和内容，本机其他账号的保留。[account] 必须已经退出登录。手机不得调用。
  /// 不分账号的（登录态、解密缓存）由 LocalContentCleaner 处理。没删干净要抛错。
  static Future<void> wipeAccount(String account) async {
    _requireDesktop();
    final userId = RegExp(r'^(?:prod|dev)_u(\d+)_$').firstMatch(account)?.group(1);
    if (userId == null) throw ArgumentError('账号前缀不对');
    final dir = _directory;
    var failed = false;
    Future<void> step(Future<void> Function() action) async {
      try {
        await action();
      } catch (_) {
        failed = true; // 其余的照删
      }
    }

    // 整个文件都属于这个账号的
    final own = RegExp('^(?:(?:chat|group)_msg_$account\\d+|mids_$account)\$');
    for (final name in await _boxNames(dir, withLocks: true)) {
      if (!own.hasMatch(name)) continue;
      await step(() async {
        await MessageCacheService.deleteBox(name);
        final compacted = File('${dir.path}/$name.hivec');
        if (await compacted.exists()) await compacted.delete();
      });
    }

    // 几个账号共用的，按键删。后面几种是早先没带环境前缀的键
    final keys = RegExp('^(?:$account|u${userId}_|group_cleared_before_${userId}_)'
        '|^(?:pinned_groups|muted_groups|expression_panel_tab|sticker_recent)_$userId\$');
    final onDisk = await _boxNames(dir);
    for (final name in const [
      AppConfig.keysBox,
      AppConfig.sessionsBox,
      'sync_state',
      'chat_local_state',
    ]) {
      if (!Hive.isBoxOpen(name) && !onDisk.contains(name)) continue;
      await step(() => _deleteKeys(dir, name, keys, account));
    }

    // 错误页清除时留下的旧文件里也可能有这个账号的密钥
    await step(() => _deleteDirectory(Directory('${dir.path}/$_quarantine')));
    await step(
        () => _deleteDirectory(Directory('${dir.path}/$_quarantinePartial')));
    if (failed) throw const FileSystemException('本机数据没有删干净');
  }

  /// 删掉 [name] 里符合 [pattern] 的键，并确认文件里也没有了。
  static Future<void> _deleteKeys(
      Directory dir, String name, RegExp pattern, String account) async {
    final wasOpen = Hive.isBoxOpen(name);
    final box = await openBox(name);
    try {
      bool ours(Object? key) => key is String && pattern.hasMatch(key);
      await box.deleteAll(box.keys.where(ours).toList());
      // Hive 的删除只追加一条记录，压缩之后旧内容才离开文件
      await box.compact();
      if (box.keys.any(ours)) throw const FileSystemException('还有没删掉的');
    } finally {
      // 关掉之后，拿着旧 box 实例的写入会失败。下面马上重开的两个，用 Hive.box() 按名字
      // 现取的写入仍会成功，这里没有挡
      await box.close();
      if (wasOpen &&
          (name == AppConfig.keysBox || name == AppConfig.sessionsBox)) {
        await openBox(name); // 到处同步读取，要马上能用
      }
    }
    // Hive 的键名是明文，还能搜到就是没压缩掉
    final file = File('${dir.path}/$name.hive');
    if (latin1.decode(await file.readAsBytes()).contains(account)) {
      throw const FileSystemException('文件里还有残留');
    }
  }

  static const String _quarantine = 'quarantine';
  static const String _quarantinePartial = 'quarantine.partial';

  /// 只给错误页的「清除本机数据并重新登录」用，用户二次确认之后调用，此时没有打开
  /// 任何 box。把**全部** box 文件（磁盘上是密文）移到 `quarantine/`，只留最近一份，
  /// 误判时还能人工恢复；之后由 [init] 生成新钥。
  /// 钥匙串不能写入并读回时什么都不动。没做完要抛错，可以再调用一次接着做。
  static Future<void> wipeAll() async {
    _requireDesktop();
    final dir = _directory;
    await _probeKeychain();
    final names = await _boxNames(dir, withLocks: true);
    final partial = Directory('${dir.path}/$_quarantinePartial');
    final files = [
      for (final name in names)
        for (final ext in ['hive', 'hivec', 'lock'])
          File('${dir.path}/$name.$ext'),
      File('${dir.path}/$_checkFile'),
    ].where((f) => f.existsSync()).toList();
    if (names.isNotEmpty) {
      // 上次全部移完、只差改名就退出了：那是完整的一份，先收好，不能和这次的混在一起
      if (files.any((f) =>
          File('${partial.path}/${f.uri.pathSegments.last}').existsSync())) {
        await _finishQuarantine(dir);
      }
      await partial.create();
      for (final file in files) {
        await file.rename('${partial.path}/${file.uri.pathSegments.last}');
      }
      await _finishQuarantine(dir);
    }
    _cipher = null;
    await LocalContentCleaner.deleteDecryptedFiles();
  }

  static Future<void> _finishQuarantine(Directory dir) async {
    final done = Directory('${dir.path}/$_quarantine');
    await _deleteDirectory(done);
    await Directory('${dir.path}/$_quarantinePartial').rename(done.path);
  }

  static Future<void> _deleteDirectory(Directory directory) async {
    if (await directory.exists()) await directory.delete(recursive: true);
  }

  /// 用一条临时的条目确认钥匙串能写入并读回，不碰主钥。
  static Future<void> _probeKeychain() async {
    if (kDebugMode && !debugUseKeychain) return;
    const name = '$_keyName.probe';
    final value = base64Encode(Hive.generateSecureKey());
    try {
      await _keychain.write(key: name, value: value).timeout(_keychainTimeout);
      final saved = await _keychain.read(key: name).timeout(_keychainTimeout);
      await _keychain.delete(key: name).timeout(_keychainTimeout);
      if (saved == value) return;
    } catch (e) {
      throw _unavailable(e);
    }
    throw const LocalStoreUnavailable('钥匙串写入后读回的不一致');
  }

  static void _requireDesktop() {
    if (!DesktopCaps.isDesktop) throw StateError('手机一律保留密钥，不能全部清除');
  }
}
